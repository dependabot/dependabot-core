using System.Collections.Immutable;
using System.IO.Enumeration;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Xml.Linq;

using NuGet.Versioning;

using NuGetUpdater.Core.Analyze;
using NuGetUpdater.Core.Discover;
using NuGetUpdater.Core.Run.ApiModel;
using NuGetUpdater.Core.Run.UpdateHandlers;
using NuGetUpdater.Core.Updater;
using NuGetUpdater.Core.Utilities;

namespace NuGetUpdater.Core.Run;

public class RunWorker
{
    private readonly string _jobId;
    private readonly IApiHandler _apiHandler;
    private readonly ILogger _logger;
    private readonly IDiscoveryWorker _discoveryWorker;
    private readonly IAnalyzeWorker _analyzeWorker;
    private readonly IUpdaterWorker _updaterWorker;

    internal static readonly JsonSerializerOptions SerializerOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.KebabCaseLower,
        WriteIndented = true,
        Converters = { new JsonStringEnumConverter(), new PullRequestConverter(), new RequirementConverter(), new VersionConverter() },
    };

    public RunWorker(string jobId, IApiHandler apiHandler, IDiscoveryWorker discoverWorker, IAnalyzeWorker analyzeWorker, IUpdaterWorker updateWorker, ILogger logger)
    {
        _jobId = jobId;
        _apiHandler = apiHandler;
        _logger = logger;
        _discoveryWorker = discoverWorker;
        _analyzeWorker = analyzeWorker;
        _updaterWorker = updateWorker;
    }

    public async Task<int> RunAsync(FileInfo jobFilePath, DirectoryInfo repoContentsPath, DirectoryInfo? caseInsensitiveRepoContentsPath, string baseCommitSha)
    {
        var jobFileContent = await File.ReadAllTextAsync(jobFilePath.FullName);
        var jobWrapper = Deserialize(jobFileContent, _logger);
        var experimentsManager = ExperimentsManager.GetExperimentsManager(jobWrapper.Job.Experiments);
        var result = await RunAsync(jobWrapper.Job, repoContentsPath, caseInsensitiveRepoContentsPath, baseCommitSha, experimentsManager);
        return result;
    }

    public async Task<int> RunAsync(Job job, DirectoryInfo repoContentsPath, DirectoryInfo? caseInsensitiveRepoContentsPath, string baseCommitSha, ExperimentsManager experimentsManager)
    {
        if (experimentsManager.FindRootDirectory)
        {
            _logger.Info("FindRootDirectory experiment is enabled; resolving root directories...");
            MSBuildHelper.RegisterMSBuild(repoContentsPath.FullName, repoContentsPath.FullName, _logger);
            job = await ResolveRootDirectoriesAsync(job, repoContentsPath.FullName);
        }

        var result = await RunScenarioHandlersWithErrorHandlingAsync(job, repoContentsPath, caseInsensitiveRepoContentsPath, baseCommitSha, experimentsManager);
        return result;
    }

    internal async Task<Job> ResolveRootDirectoriesAsync(Job job, string repoRootPath)
    {
        var originalDirectories = job.GetAllDirectories(repoRootPath);
        var resolution = await EntryPointFinder.ResolveRootDirectoriesAsync(originalDirectories, repoRootPath, _logger);
        var rootDirectories = resolution.RootDirectories;

        // The map is kept even when the list of directories is unchanged, because a directory can still resolve to
        // other roots as well as itself, for example when only some of its projects belong to another directory's
        // solution.
        job = job with
        {
            RootDirectoriesByOriginalDirectory = resolution.RootDirectoriesByJobDirectory,
            RawDirectoriesBeforeRootResolution = job.GetRawDirectories(),
        };
        if (rootDirectories.SequenceEqual(originalDirectories))
        {
            return job;
        }

        _logger.Info($"  Updated job directories from [{string.Join(", ", originalDirectories)}] to [{string.Join(", ", rootDirectories)}]");
        var updatedSource = job.Source with { Directory = null, Directories = rootDirectories.ToArray() };
        return job with { Source = updatedSource };
    }

    private static readonly ImmutableArray<IUpdateHandler> UpdateHandlers =
    [
        GroupUpdateAllVersionsHandler.Instance,
        RefreshGroupUpdatePullRequestHandler.Instance,
        CreateSecurityUpdatePullRequestHandler.Instance,
        RefreshSecurityUpdatePullRequestHandler.Instance,
        RefreshVersionUpdatePullRequestHandler.Instance,
    ];

    public static IUpdateHandler GetUpdateHandler(Job job) =>
        UpdateHandlers.FirstOrDefault(h => h.CanHandle(job)) ?? throw new InvalidOperationException("Unable to find appropriate update handler.");

    private async Task<int> RunScenarioHandlersWithErrorHandlingAsync(Job job, DirectoryInfo repoContentsPath, DirectoryInfo? caseInsensitiveRepoContentsPath, string baseCommitSha, ExperimentsManager experimentsManager)
    {
        int result = 0;
        JobErrorBase? error = null;

        try
        {
            // Register MSBuild up front so that the `Microsoft.Build` assembly is loadable for
            // the rest of the job.  This is required even on the error-handling path:
            // `JobErrorBase.ErrorFromException` references `Microsoft.Build` exception types, so
            // if a failure occurs before MSBuild is registered, JIT-compiling the error handler
            // would itself throw `FileNotFoundException` for `Microsoft.Build` and mask the real
            // error.
            MSBuildHelper.RegisterMSBuild(repoContentsPath.FullName, repoContentsPath.FullName, _logger);
            await PatchNuGetConfigFilesAsync(repoContentsPath);
            var handler = GetUpdateHandler(job);
            _logger.Info($"Starting update job of type {handler.TagName}");
            await handler.HandleAsync(job, repoContentsPath, caseInsensitiveRepoContentsPath, baseCommitSha, _discoveryWorker, _analyzeWorker, _updaterWorker, _apiHandler, experimentsManager, _logger);
        }
        catch (Exception ex)
        {
            error = JobErrorBase.ErrorFromException(ex, _jobId, repoContentsPath.FullName);
        }

        if (error is not null)
        {
            await _apiHandler.RecordUpdateJobError(error, _logger);
            result = 1;
        }

        await _apiHandler.MarkAsProcessed(new(baseCommitSha));
        return result;
    }

    internal static ImmutableArray<UpdateOperationBase> PatchInOldVersions(ImmutableArray<UpdateOperationBase> updateOperations, ProjectDiscoveryResult? projectDiscovery)
    {
        if (projectDiscovery is null)
        {
            return updateOperations;
        }

        var originalPackageVersions = projectDiscovery
            .Dependencies
            .ToDictionary(d => d.Name, d => d.Version is null ? null : NuGetVersion.Parse(d.Version), StringComparer.OrdinalIgnoreCase);
        var patchedUpdateOperations = updateOperations
            .Select(uo => uo with { OldVersion = originalPackageVersions.GetValueOrDefault(uo.DependencyName) })
            .ToImmutableArray();
        return patchedUpdateOperations;
    }

    internal static IEnumerable<(string ProjectPath, Dependency Dependency)> GetUpdateOperations(WorkspaceDiscoveryResult discovery)
    {
        // discovery is grouped by project/file then dependency, but we want to pivot and return a list of update operations sorted by dependency name then file path

        var updateOrder = new Dictionary<string, Dictionary<string, Dictionary<string, Dependency>>>(StringComparer.OrdinalIgnoreCase);
        //                     <dependency name,        <file path, specific dependencies>>

        // collect
        void CollectDependenciesForFile(string filePath, IEnumerable<Dependency> dependencies)
        {
            foreach (var dependency in dependencies)
            {
                var dependencyGroup = updateOrder.GetOrAdd(dependency.Name, () => new Dictionary<string, Dictionary<string, Dependency>>(PathComparer.Instance));
                var dependenciesForFile = dependencyGroup.GetOrAdd(filePath, () => new Dictionary<string, Dependency>(StringComparer.OrdinalIgnoreCase));
                dependenciesForFile[dependency.Name] = dependency;
            }
        }
        foreach (var project in discovery.Projects)
        {
            var projectPath = Path.Join(discovery.Path, project.FilePath).FullyNormalizedRootedPath();
            CollectDependenciesForFile(projectPath, project.Dependencies);
        }

        if (discovery.GlobalJson is not null)
        {
            var globalJsonPath = Path.Join(discovery.Path, discovery.GlobalJson.FilePath).FullyNormalizedRootedPath();
            CollectDependenciesForFile(globalJsonPath, discovery.GlobalJson.Dependencies);
        }

        if (discovery.DotNetToolsJson is not null)
        {
            var dotnetToolsJsonPath = Path.Join(discovery.Path, discovery.DotNetToolsJson.FilePath).FullyNormalizedRootedPath();
            CollectDependenciesForFile(dotnetToolsJsonPath, discovery.DotNetToolsJson.Dependencies);
        }

        // return
        foreach (var dependencyName in updateOrder.Keys.OrderBy(k => k, StringComparer.OrdinalIgnoreCase))
        {
            var fileDependencies = updateOrder[dependencyName];
            foreach (var filePath in fileDependencies.Keys.OrderBy(p => p, PathComparer.Instance))
            {
                var dependencies = fileDependencies[filePath];
                var dependency = dependencies[dependencyName];
                yield return (filePath, dependency);
            }
        }
    }

    internal static DependencyInfo GetDependencyInfo(Job job, Dependency dependency, IEnumerable<GroupMatcher> groupMatchers, bool allowCooldown)
    {
        var dependencyVersion = NuGetVersion.Parse(dependency.Version!);
        var securityAdvisories = job.SecurityAdvisories.Where(s => s.DependencyName.Equals(dependency.Name, StringComparison.OrdinalIgnoreCase)).ToArray();
        var isVulnerable = securityAdvisories.Any(s => (s.AffectedVersions ?? []).Any(v => v.IsSatisfiedBy(dependencyVersion)));
        var ignoredVersions = job.IgnoreConditions
            .Where(c => FileSystemName.MatchesSimpleExpression(c.DependencyName, dependency.Name))
            .Select(c => c.VersionRequirement)
            .Where(r => r is not null)
            .Cast<Requirement>()
            .ToImmutableArray();
        var vulnerabilities = securityAdvisories.Select(s => new SecurityVulnerability()
        {
            DependencyName = dependency.Name,
            PackageManager = "nuget",
            VulnerableVersions = s.AffectedVersions ?? [],
            SafeVersions = s.SafeVersions.ToImmutableArray(),
        }).ToImmutableArray();
        var ignoredUpdateTypes = job.IgnoreConditions
            .Where(c => FileSystemName.MatchesSimpleExpression(c.DependencyName, dependency.Name))
            .SelectMany(c => c.UpdateTypes ?? [])
            .ToHashSet();

        if (!job.SecurityUpdatesOnly)
        {
            var matchingAllowRules = job.AllowedUpdates
                .Where(a => a.MatchesDependencyName(dependency.Name))
                .Where(a => a.DependencyType switch
                {
                    ApiModel.DependencyType.All => true,
                    ApiModel.DependencyType.Indirect => !dependency.IsTopLevel,
                    // NuGet reports dependencies as production.
                    ApiModel.DependencyType.Development => false,
                    _ => dependency.IsTopLevel,
                })
                .ToArray();
            // a matching rule with null or empty update types permits everything, matching the Ruby updater's behavior
            if (matchingAllowRules.Length > 0 && matchingAllowRules.All(a => a.UpdateTypes is { Length: > 0 }))
            {
                // the guard above ensures every UpdateTypes is non-null
                var allowedUpdateTypes = matchingAllowRules.SelectMany(a => a.UpdateTypes!).ToHashSet();
                ignoredUpdateTypes.UnionWith(Enum.GetValues<ConditionUpdateType>().Except(allowedUpdateTypes));
            }
        }

        // if an update type isn't explicitly allowed by a group matcher, add it to the ignored set
        foreach (var groupMatcher in groupMatchers)
        {
            if (groupMatcher.IsMatch(dependency.Name))
            {
                // group update types defaults to everything, so if it's not allowed then it's to be ignored
                var allowedUpdateTypes = new HashSet<GroupUpdateType>(groupMatcher.UpdateTypes);
                if (!allowedUpdateTypes.Contains(GroupUpdateType.Major))
                {
                    ignoredUpdateTypes.Add(ConditionUpdateType.SemVerMajor);
                }
                if (!allowedUpdateTypes.Contains(GroupUpdateType.Minor))
                {
                    ignoredUpdateTypes.Add(ConditionUpdateType.SemVerMinor);
                }
                if (!allowedUpdateTypes.Contains(GroupUpdateType.Patch))
                {
                    ignoredUpdateTypes.Add(ConditionUpdateType.SemVerPatch);
                }
            }
        }

        // while it would be nice to lift the cooldown options into the IgnoredUpdateTypes field, we don't know the
        // publish date of the packages, so we have to pass along the whole object for the version finder to sort out
        var includeCooldown = allowCooldown &&
            job.Cooldown is not null &&
            job.Cooldown.AppliesToPackage(dependency.Name);
        var dependencyInfo = new DependencyInfo()
        {
            Name = dependency.Name,
            Version = dependencyVersion.ToString(),
            IsVulnerable = isVulnerable,
            IgnoredVersions = ignoredVersions,
            Vulnerabilities = vulnerabilities,
            IgnoredUpdateTypes = [.. ignoredUpdateTypes.OrderBy(t => t)],
            Cooldown = includeCooldown ? job.Cooldown : null,
        };
        return dependencyInfo;
    }

    internal static string EnsureCorrectFileCasing(string repoRelativePath, string repoRoot, ILogger logger)
    {
        var fullPath = Path.Join(repoRoot, repoRelativePath);
        var resolvedNames = PathHelper.ResolveCaseInsensitivePathsInsideRepoRoot(fullPath, repoRoot);
        if (resolvedNames is null)
        {
            logger.Info($"Unable to resolve correct case for file [{repoRelativePath}]; returning original.");
            return repoRelativePath;
        }

        if (resolvedNames.Count != 1)
        {
            logger.Info($"Expected exactly 1 normalized file path for [{repoRelativePath}], instead found {resolvedNames.Count}: {string.Join(", ", resolvedNames)}");
            return repoRelativePath;
        }

        var resolvedName = resolvedNames[0];
        var relativeResolvedName = Path.GetRelativePath(repoRoot, resolvedName).FullyNormalizedRootedPath();
        return relativeResolvedName;
    }

    internal static UpdatedDependencyList GetUpdatedDependencyListFromDiscovery(WorkspaceDiscoveryResult discoveryResult, string repoRoot, ILogger logger, HashSet<string> initiallyExistingFiles)
    {
        string GetFullRepoPath(string path)
        {
            // ensures `path\to\file` is `/path/to/file`
            return Path.Join(discoveryResult.Path, path).FullyNormalizedRootedPath();
        }

        bool IsInitiallyPresent(string filePath)
        {
            return !ModifiedFilesTracker.IsFileNotInitiallyPresent(Path.Join(discoveryResult.Path, filePath).NormalizePathToUnix(), initiallyExistingFiles);
        }

        var auxiliaryFiles = new List<string>();
        if (discoveryResult.GlobalJson is not null && IsInitiallyPresent(discoveryResult.GlobalJson.FilePath))
        {
            auxiliaryFiles.Add(GetFullRepoPath(discoveryResult.GlobalJson.FilePath));
        }
        if (discoveryResult.DotNetToolsJson is not null && IsInitiallyPresent(discoveryResult.DotNetToolsJson.FilePath))
        {
            auxiliaryFiles.Add(GetFullRepoPath(discoveryResult.DotNetToolsJson.FilePath));
        }

        foreach (var project in discoveryResult.Projects)
        {
            var projectDirectory = Path.GetDirectoryName(project.FilePath);
            foreach (var extraFile in project.ImportedFiles.Concat(project.AdditionalFiles))
            {
                var extraFileFullPath = Path.Join(projectDirectory, extraFile);
                if (!IsInitiallyPresent(extraFileFullPath))
                {
                    continue;
                }

                var extraFileRepoPath = GetFullRepoPath(extraFileFullPath);
                auxiliaryFiles.Add(extraFileRepoPath);
            }
        }

        var allDependenciesWithFilePath = discoveryResult.Projects
            .Where(p => IsInitiallyPresent(p.FilePath))
            .SelectMany(p =>
            {
                return p.Dependencies
                    .Where(d => d.Version is not null)
                    .Select(d =>
                        (p.FilePath, new ReportedDependency()
                        {
                            Name = d.Name,
                            Requirements = [new ReportedRequirement()
                                {
                                    File = GetFullRepoPath(p.FilePath),
                                    Requirement = d.Version!,
                                    Groups = ["dependencies"],
                                }],
                            Version = d.Version,
                        }));
            }).ToList();

        var nonProjectDependencySet = new (string?, IEnumerable<Dependency>)[]
        {
            (discoveryResult.GlobalJson is not null && IsInitiallyPresent(discoveryResult.GlobalJson.FilePath) ? discoveryResult.GlobalJson.FilePath : null, discoveryResult.GlobalJson?.Dependencies ?? []),
            (discoveryResult.DotNetToolsJson is not null && IsInitiallyPresent(discoveryResult.DotNetToolsJson.FilePath) ? discoveryResult.DotNetToolsJson.FilePath : null, discoveryResult.DotNetToolsJson?.Dependencies ?? []),
        };

        foreach (var (filePath, dependencies) in nonProjectDependencySet)
        {
            if (filePath is null)
            {
                continue;
            }

            allDependenciesWithFilePath.AddRange(dependencies
                .Where(d => d.Version is not null)
                .Select(d =>
                    (filePath, new ReportedDependency()
                    {
                        Name = d.Name,
                        Requirements = [new ReportedRequirement()
                            {
                                File = GetFullRepoPath(filePath),
                                Requirement = d.Version!,
                                Groups = ["dependencies"],
                            }],
                        Version = d.Version,
                    })));
        }

        var sortedDependencies = allDependenciesWithFilePath
            .OrderBy(pair => Path.Join(discoveryResult.Path, pair.FilePath).FullyNormalizedRootedPath(), PathComparer.Instance)
            .ThenBy(pair => pair.Item2.Name, StringComparer.OrdinalIgnoreCase)
            .Select(pair => pair.Item2)
            .ToArray();

        var dependencyFiles = discoveryResult.Projects
            .Where(p => IsInitiallyPresent(p.FilePath))
            .Select(p => GetFullRepoPath(p.FilePath))
            .Concat(auxiliaryFiles)
            .Select(p => EnsureCorrectFileCasing(p, repoRoot, logger))
            .Distinct()
            .OrderBy(p => p)
            .ToArray();

        var updatedDependencyList = new UpdatedDependencyList()
        {
            Dependencies = sortedDependencies,
            DependencyFiles = dependencyFiles,
        };
        return updatedDependencyList;
    }

    public static JobFile Deserialize(string json) => Deserialize(json, new ConsoleLogger());

    public static JobFile Deserialize(string json, ILogger logger)
    {
        var options = GetDeserializerOptions(logger);
        var jobFile = JsonSerializer.Deserialize<JobFile>(json, options);
        if (jobFile is null)
        {
            throw new InvalidOperationException("Unable to deserialize job wrapper.");
        }

        if (jobFile.Job.PackageManager != "nuget")
        {
            throw new InvalidOperationException("Package manager must be 'nuget'");
        }

        return jobFile;
    }

    internal static JsonSerializerOptions GetDeserializerOptions(ILogger logger)
    {
        var options = new JsonSerializerOptions(SerializerOptions);
        options.Converters.Insert(0, new JobCommandConverter(logger));
        options.Converters.Insert(0, new PullRequestVersionConverter(logger));
        return options;
    }

    internal static string AddInsecureConnectionsAttribute(string nugetConfigContents)
    {
        try
        {
            var doc = XDocument.Parse(nugetConfigContents, LoadOptions.PreserveWhitespace);
            var ns = doc.Root?.Name.Namespace ?? XNamespace.None;
            var packageSources = doc.Root?.Element(ns + "packageSources");
            if (packageSources is null)
            {
                return nugetConfigContents;
            }

            foreach (var addElement in packageSources.Elements(ns + "add"))
            {
                if (addElement.Attribute("allowInsecureConnections") is not null)
                {
                    continue;
                }

                var valueAttr = addElement.Attribute("value");
                if (valueAttr is null)
                {
                    continue;
                }

                if (valueAttr.Value.StartsWith("http://", StringComparison.OrdinalIgnoreCase))
                {
                    addElement.SetAttributeValue("allowInsecureConnections", "true");
                }
            }

            var result = doc.ToString(SaveOptions.DisableFormatting);
            if (doc.Declaration is not null)
            {
                result = doc.Declaration.ToString() + result;
            }

            return result;
        }
        catch
        {
            return nugetConfigContents;
        }
    }

    /// <summary>
    /// Scans the repo for all NuGet.Config files (case-insensitive) and adds
    /// <c>allowInsecureConnections="true"</c> to any package source using an <c>http://</c> URL.
    /// This allows NuGet to restore from insecure feeds without requiring the attribute to be
    /// present in the original config file.
    /// </summary>
    private static async Task PatchNuGetConfigFilesAsync(DirectoryInfo repoContentsPath)
    {
        var options = new EnumerationOptions
        {
            RecurseSubdirectories = true,
            MatchCasing = MatchCasing.CaseInsensitive,
            IgnoreInaccessible = true,
        };
        var configFiles = Directory.EnumerateFiles(repoContentsPath.FullName, "nuget.config", options);

        foreach (var configFile in configFiles)
        {
            var contents = await File.ReadAllTextAsync(configFile);
            var patched = AddInsecureConnectionsAttribute(contents);
            if (patched != contents)
            {
                await File.WriteAllTextAsync(configFile, patched);
            }
        }
    }
}
