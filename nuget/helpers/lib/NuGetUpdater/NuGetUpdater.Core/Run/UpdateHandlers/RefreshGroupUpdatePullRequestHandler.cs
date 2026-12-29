using System.Collections.Immutable;

using NuGet.Versioning;

using NuGetUpdater.Core.Analyze;
using NuGetUpdater.Core.Discover;
using NuGetUpdater.Core.Run.ApiModel;
using NuGetUpdater.Core.Updater;
using NuGetUpdater.Core.Utilities;

namespace NuGetUpdater.Core.Run.UpdateHandlers;

internal class RefreshGroupUpdatePullRequestHandler : IUpdateHandler
{
    public static IUpdateHandler Instance { get; } = new RefreshGroupUpdatePullRequestHandler();

    public string TagName => "update_version_group_pr";

    public bool CanHandle(Job job)
    {
        if (job.Dependencies.Length == 0)
        {
            return false;
        }

        if (job.DependencyGroupToRefresh is null)
        {
            return false;
        }

        if (job.GetRawDirectories().Length > 1)
        {
            return true;
        }

        if (job.SecurityUpdatesOnly)
        {
            if (job.Dependencies.Length > 1)
            {
                return true;
            }

            if (job.DependencyGroups.Any(g => g.IsSecurity()))
            {
                return true;
            }

            return false;
        }

        return job.UpdatingAPullRequest;
    }

    public async Task HandleAsync(Job job, DirectoryInfo originalRepoContentsPath, DirectoryInfo? caseInsensitiveRepoContentsPath, string baseCommitSha, IDiscoveryWorker discoveryWorker, IAnalyzeWorker analyzeWorker, IUpdaterWorker updaterWorker, IApiHandler apiHandler, ExperimentsManager experimentsManager, ILogger logger)
    {
        var repoContentsPath = caseInsensitiveRepoContentsPath ?? originalRepoContentsPath;
        if (job.DependencyGroupToRefresh is null)
        {
            throw new InvalidOperationException($"{nameof(job.DependencyGroupToRefresh)} must be non-null.");
        }

        var group = job.ResolveDependencyGroupToRefresh();
        if (group is null)
        {
            var configuredGroup = job.FindConfiguredDependencyGroup(job.DependencyGroupToRefresh);
            if (configuredGroup?.IsGroupedByDependencyName == true)
            {
                logger.Info($"Closing obsolete aggregate pull request for dependency-name group {configuredGroup.Name}.");
                await this.ReportUpdaterStarted(apiHandler);
                await apiHandler.ClosePullRequest(ClosePullRequest.WithUpdateNoLongerPossible(job));
                return;
            }

            throw new InvalidOperationException($"Dependency group {job.DependencyGroupToRefresh} not found.");
        }

        logger.Info($"Starting update for group {group.Name}");
        await this.ReportUpdaterStarted(apiHandler);

        var isDynamicSubgroup = group.IsGroupedByDependencyName &&
            !job.DependencyGroups.Any(
                g => g.Name.Equals(job.DependencyGroupToRefresh, StringComparison.OrdinalIgnoreCase));
        var groupMatcher = group.GetGroupMatcher();
        var jobDependencies = job.Dependencies.ToHashSet(StringComparer.OrdinalIgnoreCase);

        // A version update refreshes every member of a configured group, as the core updater does, so a dependency
        // that became updatable after the pull request was opened joins it. New group pull requests aren't raised
        // while this one is open, so otherwise that dependency would wait until the pull request was closed.
        var refreshesWholeGroup = job.UpdatingAPullRequest && !job.SecurityUpdatesOnly && !isDynamicSubgroup;

        // A dependency that isn't in the pull request yet only joins it if a new group pull request could have
        // included it, and not when another group's open pull request already updates it.
        var creationJob = job with { UpdatingAPullRequest = false };
        var directoryRefreshes = new List<DirectoryRefresh>();
        bool IsEligibleNewMember(Dependency dependency, string projectPath) =>
            creationJob.IsUpdatePermitted(dependency) &&
            !IsInOtherGroupPullRequest(dependency.Name, projectPath);

        // A project can belong to several of the job's directories, for example when solutions in two of them include
        // it. Its update is only recorded under one of those, so another group's pull request for any directory that
        // discovered the project covers it. Projects that aren't shared are only covered under their own directory.
        bool IsInOtherGroupPullRequest(string dependencyName, string projectPath) =>
            directoryRefreshes
                .Where(d => d.UpdatableFiles.Contains(projectPath))
                .Any(d => job.IsDependencyInOtherGroupPullRequest(dependencyName, d.Directory, group.Name));

        // An update can also change files that other projects use, such as a shared Directory.Packages.props or a
        // referenced project. It then updates the dependency for every project that has it and uses one of those files,
        // so another group's pull request for the directories of those projects covers it too.
        bool ChangesDependencyInOtherGroupPullRequest(UpdateOperationBase operation, string projectPath)
        {
            var updatedFiles = operation.UpdatedFiles.Select(f => f.FullyNormalizedRootedPath()).ToArray();
            return IsInOtherGroupPullRequest(operation.DependencyName, projectPath) ||
                directoryRefreshes
                    .Where(d => d.FilesByDependency.TryGetValue(operation.DependencyName, out var files) && files.Overlaps(updatedFiles))
                    .Any(d => job.IsDependencyInOtherGroupPullRequest(operation.DependencyName, d.Directory, group.Name));
        }

        var updateOperationsPerformed = new List<UpdateOperationBase>();
        var updatedDependencies = new List<ReportedDependency>();
        var updatedDependenciesWithDirectories = new List<ReportedDependencyWithDirectory>();
        var allUpdatedDependencyFiles = ImmutableArray.Create<DependencyFile>();
        var updatedGroupDirectories = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var attemptedExistingMembers = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var existingMembersWithNoUpdates = new List<(string Name, string Directory, string ProjectPath, NuGetVersion TargetVersion)>();
        var existingMembersAlreadyAtTarget = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var existingMembersNotAtTarget = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var initialFiles = ModifiedFilesTracker.GetInitiallyExistingFiles(repoContentsPath);

        // Updates one dependency in all of a directory's projects. Returns `null` if it failed. The snapshot is given
        // for a dependency that would only be joining the pull request: a failure that would otherwise end the job is
        // then returned instead, and the files are saved before the updater first runs so the caller can undo its edits.
        async Task<MemberUpdate?> UpdateMemberAsync(DirectoryRefresh directoryRefresh, string dependencyName, JoiningMemberSnapshot? joiningMemberSnapshot)
        {
            var isNewMember = joiningMemberSnapshot is not null;
            var discoveryResult = directoryRefresh.DiscoveryResult;
            var relevantDependenciesToUpdate = directoryRefresh.GroupUpdateOperations[dependencyName]
                .Where(o => !job.IsDependencyIgnoredByNameOnly(o.Dependency.Name))
                .Where(o => !isNewMember || IsEligibleNewMember(o.Dependency, o.ProjectPath))
                .Select(o => (o.ProjectPath, o.Dependency, RunWorker.GetDependencyInfo(job, o.Dependency, groupMatchers: [groupMatcher], allowCooldown: true)))
                .ToArray();
            var memberUpdate = new MemberUpdate([], []);
            var isSnapshotTaken = false;
            foreach (var (projectPath, dependency, dependencyInfo) in relevantDependenciesToUpdate)
            {
                AnalysisResult analysisResult;
                try
                {
                    analysisResult = await analyzeWorker.RunAsync(repoContentsPath.FullName, discoveryResult, dependencyInfo);
                }
                catch (Exception ex) when (isNewMember && ex is not OperationCanceledException)
                {
                    // a thrown failure ends the job, which records it, unless the dependency is only joining
                    logger.Error($"Error analyzing {dependency.Name} in {projectPath}: {ex}");
                    return null;
                }

                if (analysisResult.Error is not null)
                {
                    logger.Error($"Error analyzing {dependency.Name} in {projectPath}: {analysisResult.Error.GetReport()}");
                    await apiHandler.RecordUpdateJobError(analysisResult.Error, logger);
                    return null;
                }

                if (!analysisResult.CanUpdate)
                {
                    logger.Info($"No updatable version found for {dependency.Name} in {projectPath}.");
                    continue;
                }

                if (isNewMember &&
                    !groupMatcher.IsAllowedByVersion(NuGetVersion.Parse(dependency.Version!), NuGetVersion.Parse(analysisResult.UpdatedVersion)))
                {
                    logger.Info($"Dependency {dependency.Name} skipped for group {group.Name} because update type was not allowed.");
                    continue;
                }

                if (joiningMemberSnapshot is null)
                {
                    attemptedExistingMembers.Add(dependencyName);
                }
                else if (!isSnapshotTaken)
                {
                    await joiningMemberSnapshot.AddDirectoryAsync(discoveryResult, relevantDependenciesToUpdate.Select(d => d.ProjectPath));
                    isSnapshotTaken = true;
                }

                logger.Info($"Attempting update of {dependency.Name} from {dependency.Version} to {analysisResult.UpdatedVersion} for {projectPath}.");
                var projectDiscovery = discoveryResult.GetProjectDiscoveryFromPath(projectPath);
                UpdateOperationResult updaterResult;
                try
                {
                    updaterResult = await updaterWorker.RunAsync(repoContentsPath.FullName, projectPath, dependency.Name, dependency.Version!, analysisResult.UpdatedVersion, dependency.IsTopLevel);
                }
                catch (Exception ex) when (isNewMember && ex is not OperationCanceledException)
                {
                    logger.Error($"Error updating {dependency.Name} in {projectPath}: {ex}");
                    return null;
                }

                if (updaterResult.Error is not null)
                {
                    logger.Error($"Error updating {dependency.Name} in {projectPath}: {updaterResult.Error.GetReport()}");
                    await apiHandler.RecordUpdateJobError(updaterResult.Error, logger);
                    return null;
                }

                if (updaterResult.UpdateOperations.Length == 0)
                {
                    logger.Info($"Performed no updates for {dependency.Name} in {projectPath}, but no error reported.");
                    if (!isNewMember)
                    {
                        existingMembersWithNoUpdates.Add((dependency.Name, directoryRefresh.Directory, projectPath, NuGetVersion.Parse(analysisResult.UpdatedVersion)));
                    }

                    continue;
                }

                var patchedUpdateOperations = RunWorker.PatchInOldVersions(updaterResult.UpdateOperations, projectDiscovery);
                foreach (var o in patchedUpdateOperations)
                {
                    logger.Info($"Update operation performed: {o.GetReport(includeFileNames: true)}");
                }

                if (isNewMember)
                {
                    // The update can also change other dependencies, for example by pinning a transitive one, and it can
                    // change this one or those for other projects through a shared file. If another group's open pull
                    // request already updates one of them there, both pull requests would change it, so the joining
                    // dependency is left out, as it is when it's in that pull request itself.
                    var dependenciesInOtherGroupPullRequests = patchedUpdateOperations
                        .Where(o => ChangesDependencyInOtherGroupPullRequest(o, projectPath))
                        .Select(o => o.DependencyName)
                        .Distinct(StringComparer.OrdinalIgnoreCase)
                        .OrderBy(n => n, StringComparer.OrdinalIgnoreCase)
                        .ToArray();
                    if (dependenciesInOtherGroupPullRequests.Length > 0)
                    {
                        logger.Info($"Updating {dependency.Name} in {projectPath} changes {string.Join(", ", dependenciesInOtherGroupPullRequests)} where another group's pull request already updates it.");
                        return null;
                    }
                }

                memberUpdate.Dependencies.AddRange(patchedUpdateOperations
                    .Select(o => o.ToReportedDependency(projectPath, directoryRefresh.UpdatedDependencyList.Dependencies, analysisResult.UpdatedDependencies)));
                memberUpdate.Operations.AddRange(patchedUpdateOperations);
            }

            return memberUpdate;
        }

        void AddToPullRequest(DirectoryRefresh directoryRefresh, MemberUpdate memberUpdate)
        {
            updatedDependencies.AddRange(memberUpdate.Dependencies);
            updatedDependenciesWithDirectories.AddRange(memberUpdate.Dependencies.Select(d => ReportedDependencyWithDirectory.From(d, directoryRefresh.Directory)));
            updateOperationsPerformed.AddRange(memberUpdate.Operations);
            if (memberUpdate.Operations.Count > 0)
            {
                updatedGroupDirectories.Add(directoryRefresh.Directory);
            }
        }

        // The dependencies already in the pull request are updated in every directory before any that would join it. A
        // joining dependency's edits stay on disk once it succeeds, and directories can share files such as
        // Directory.Packages.props, so updating it earlier could leave a shared dependency at a version that makes an
        // existing member's update fail, here or in a later directory, which would stop every refresh.
        foreach (var directory in job.GetAllDirectories(repoContentsPath.FullName))
        {
            var discoveryResult = await discoveryWorker.RunAsync(repoContentsPath.FullName, directory);
            logger.ReportDiscovery(discoveryResult);
            if (discoveryResult.Error is not null)
            {
                await apiHandler.RecordUpdateJobError(discoveryResult.Error, logger);
                return;
            }

            var updatedDependencyList = RunWorker.GetUpdatedDependencyListFromDiscovery(discoveryResult, originalRepoContentsPath.FullName, logger, initialFiles);
            await apiHandler.UpdateDependencyList(updatedDependencyList);

            var updateOperationsToPerform = RunWorker.GetUpdateOperations(discoveryResult).ToArray();
            var groupedUpdateOperationsToPerform = updateOperationsToPerform
                .GroupBy(o => o.Dependency.Name, StringComparer.OrdinalIgnoreCase)
                .Where(g => refreshesWholeGroup || jobDependencies.Contains(g.Key))
                .Where(g => groupMatcher.IsMatch(g.Key))
                .ToImmutableSortedDictionary(g => g.Key, g => g.ToImmutableArray(), StringComparer.OrdinalIgnoreCase);
            logger.Info($"Updating dependencies: {string.Join(", ", groupedUpdateOperationsToPerform.Keys)}");

            var directoryRefresh = new DirectoryRefresh(
                directory,
                discoveryResult,
                updatedDependencyList,
                groupedUpdateOperationsToPerform,
                updateOperationsToPerform.Select(o => o.ProjectPath).ToImmutableHashSet(PathComparer.Instance),
                GetFilesByDependency(discoveryResult));
            directoryRefreshes.Add(directoryRefresh);

            var tracker = new ModifiedFilesTracker(originalRepoContentsPath, initialFiles, logger);
            await tracker.StartTrackingAsync(discoveryResult);
            foreach (var dependencyName in groupedUpdateOperationsToPerform.Keys.Where(jobDependencies.Contains))
            {
                // An error on a dependency already in the pull request stops the refresh, so the pull request isn't
                // replaced by one without it.
                var memberUpdate = await UpdateMemberAsync(directoryRefresh, dependencyName, joiningMemberSnapshot: null);
                if (memberUpdate is null)
                {
                    return;
                }

                AddToPullRequest(directoryRefresh, memberUpdate);
            }

            var updatedDependencyFiles = await tracker.StopTrackingAsync();
            allUpdatedDependencyFiles = ModifiedFilesTracker.MergeUpdatedFileSet(allUpdatedDependencyFiles, updatedDependencyFiles);
        }

        // A dependency that would only be joining is left out if it can't be updated, so it doesn't hold up the ones
        // already in the pull request. It's updated in all of the directories or none: its updates are kept aside until
        // every directory has succeeded, and a failure in any of them undoes its edits in all of them. As when a group
        // pull request is created, the updates come from the discovery that was done before any dependency joined.
        var joiningMemberNames = directoryRefreshes
            .SelectMany(d => d.GroupUpdateOperations.Keys)
            .Where(n => !jobDependencies.Contains(n))
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .OrderBy(n => n, StringComparer.OrdinalIgnoreCase)
            .ToArray();
        if (joiningMemberNames.Length > 0)
        {
            var trackers = new List<ModifiedFilesTracker>();
            foreach (var directoryRefresh in directoryRefreshes)
            {
                var tracker = new ModifiedFilesTracker(originalRepoContentsPath, initialFiles, logger);
                await tracker.StartTrackingAsync(directoryRefresh.DiscoveryResult);
                trackers.Add(tracker);
            }

            foreach (var dependencyName in joiningMemberNames)
            {
                var snapshot = new JoiningMemberSnapshot(originalRepoContentsPath, repoContentsPath, initialFiles, logger);
                var memberUpdates = new List<(DirectoryRefresh DirectoryRefresh, MemberUpdate MemberUpdate)>();
                var memberFailed = false;
                foreach (var directoryRefresh in directoryRefreshes.Where(d => d.GroupUpdateOperations.ContainsKey(dependencyName)))
                {
                    var memberUpdate = await UpdateMemberAsync(directoryRefresh, dependencyName, snapshot);
                    if (memberUpdate is null)
                    {
                        logger.Info($"Dependency {dependencyName} skipped for group {group.Name} because it could not be updated in {directoryRefresh.Directory}.");
                        memberFailed = true;
                        break;
                    }

                    memberUpdates.Add((directoryRefresh, memberUpdate));
                }

                if (memberFailed)
                {
                    await snapshot.RestoreAsync();
                    continue;
                }

                foreach (var (directoryRefresh, memberUpdate) in memberUpdates)
                {
                    AddToPullRequest(directoryRefresh, memberUpdate);
                }
            }

            foreach (var tracker in trackers)
            {
                var updatedDependencyFiles = await tracker.StopTrackingAsync();
                allUpdatedDependencyFiles = ModifiedFilesTracker.MergeUpdatedFileSet(allUpdatedDependencyFiles, updatedDependencyFiles);
            }
        }

        var updatedDependencyNames = updatedDependenciesWithDirectories
            .Select(d => d.Name)
            .ToHashSet(StringComparer.OrdinalIgnoreCase);

        // The updater returns no operations both when it can't update a dependency (for example when it can't resolve a
        // conflict) and when the dependency is already at its target version. Another dependency's update can move an
        // existing member there without reporting it, for example an unpinned transitive dependency, so discovery is run
        // again to tell the two apart. A member that an update reports, for example in another project that shares the
        // file it's set in, doesn't need the check.
        var unreportedExistingMembersByDirectory = existingMembersWithNoUpdates
            .Where(m => !updatedDependencyNames.Contains(m.Name))
            .GroupBy(m => m.Directory);
        foreach (var unreportedExistingMembers in unreportedExistingMembersByDirectory)
        {
            var currentDiscoveryResult = await discoveryWorker.RunAsync(repoContentsPath.FullName, unreportedExistingMembers.Key);
            logger.ReportDiscovery(currentDiscoveryResult);
            if (currentDiscoveryResult.Error is not null)
            {
                await apiHandler.RecordUpdateJobError(currentDiscoveryResult.Error, logger);
                return;
            }

            foreach (var (name, _, projectPath, targetVersion) in unreportedExistingMembers)
            {
                var currentVersionString = currentDiscoveryResult.GetProjectDiscoveryFromPath(projectPath)?.Dependencies
                    .FirstOrDefault(d => d.Name.Equals(name, StringComparison.OrdinalIgnoreCase))?.Version;
                if (NuGetVersion.TryParse(currentVersionString, out var currentVersion) && currentVersion >= targetVersion)
                {
                    logger.Info($"Dependency {name} in {projectPath} is already at {currentVersion} after the other updates.");
                    existingMembersAlreadyAtTarget.Add(name);
                }
                else
                {
                    existingMembersNotAtTarget.Add(name);
                }
            }
        }

        // A dependency already in the pull request that the updater was asked to update, that no update reports, and
        // that isn't at its target version wasn't updated. Leave the pull request in place, as after an updater error,
        // rather than replace it with one that drops that dependency. The failure is reported, since new pull requests
        // for the group wait for this one.
        var existingMembersNotUpdated = attemptedExistingMembers
            .Where(n => !updatedDependencyNames.Contains(n))
            .Where(n => !existingMembersAlreadyAtTarget.Contains(n) || existingMembersNotAtTarget.Contains(n))
            .OrderBy(n => n, StringComparer.OrdinalIgnoreCase)
            .ToArray();
        if (job.UpdatingAPullRequest && existingMembersNotUpdated.Length > 0)
        {
            logger.Warn($"Leaving the pull request for group {group.Name} unchanged because these dependencies could not be updated: {string.Join(", ", existingMembersNotUpdated)}.");
            await apiHandler.RecordUpdateJobError(new UpdateNotPossible(existingMembersNotUpdated), logger);
            return;
        }

        if (updatedDependenciesWithDirectories.Count == 0)
        {
            var close = ClosePullRequest.WithUpdateNoLongerPossible(job);
            logger.Info(close.GetReport());
            await apiHandler.ClosePullRequest(close);
            return;
        }

        var textGroupName = isDynamicSubgroup ? group.Name : null;
        var commitMessage = PullRequestTextGenerator.GetPullRequestCommitMessage(
            job,
            [.. updateOperationsPerformed],
            textGroupName,
            group.DependencyNameGroupTarget,
            updatedGroupDirectories);
        var prTitle = PullRequestTextGenerator.GetPullRequestTitle(
            job,
            [.. updateOperationsPerformed],
            textGroupName,
            group.DependencyNameGroupTarget,
            updatedGroupDirectories);
        var prBody = await PullRequestTextGenerator.GetPullRequestBodyAsync(job, [.. updateOperationsPerformed], [.. updatedDependencies], experimentsManager);
        // The pull request being refreshed holds `job.Dependencies`. If the refreshed update no longer covers exactly
        // those dependencies (one is already current on the base branch, another joined the group, or the update now
        // pins another), the new pull request replaces it, so it has to be closed rather than updated or left open
        // beside the new one. This mirrors `should_replace_existing_pr?` in the core updater.
        var dependenciesChanged = job.UpdatingAPullRequest && !updatedDependencyNames.SetEquals(jobDependencies);
        var existingPullRequest = isDynamicSubgroup
            ? job.GetExistingGroupPullRequestForDependencies(updatedDependenciesWithDirectories, considerVersions: true, group.Name)
            : job.GetExistingPullRequestForDependencies(updatedDependenciesWithDirectories, considerVersions: true);
        if (existingPullRequest is not null && !dependenciesChanged)
        {
            await apiHandler.UpdatePullRequest(new UpdatePullRequest()
            {
                DependencyNames = [.. jobDependencies.OrderBy(n => n, StringComparer.OrdinalIgnoreCase)],
                DependencyGroup = group.Name,
                UpdatedDependencyFiles = [.. allUpdatedDependencyFiles],
                BaseCommitSha = baseCommitSha,
                CommitMessage = commitMessage,
                PrTitle = prTitle,
                PrBody = prBody,
            });
        }
        else
        {
            var existingPrButDifferent = isDynamicSubgroup
                ? job.GetExistingGroupPullRequestForDependencies(updatedDependenciesWithDirectories, considerVersions: false, group.Name)
                : job.GetExistingPullRequestForDependencies(updatedDependenciesWithDirectories, considerVersions: false);
            // A refresh that creates a pull request replaces the one it was refreshing, even when the lookups above
            // can't find that pull request (for example because root-directory resolution changed the directory its
            // updates are reported in), so it's always closed rather than left open beside the new one.
            if (existingPrButDifferent is not null || job.UpdatingAPullRequest)
            {
                await apiHandler.ClosePullRequest(ClosePullRequest.WithDependenciesChanged(job));
            }

            await apiHandler.CreatePullRequest(new CreatePullRequest()
            {
                Dependencies = [.. updatedDependenciesWithDirectories],
                UpdatedDependencyFiles = [.. allUpdatedDependencyFiles],
                BaseCommitSha = baseCommitSha,
                CommitMessage = commitMessage,
                PrTitle = prTitle,
                PrBody = prBody,
                DependencyGroup = group.Name,
            });
        }
    }

    // The updater looks for global.json and .config/dotnet-tools.json from each project's own directory, so it can edit
    // a copy nearer the project than the one discovery found for the job directory, which the tracker's snapshot doesn't
    // include. Their contents are read here so that a skipped dependency's edits to them can be undone as well.
    private static async Task<Dictionary<string, byte[]>> ReadProjectNonProjectFilesAsync(string repoRootPath, IEnumerable<string> projectPaths)
    {
        var fileContents = new Dictionary<string, byte[]>(PathComparer.Instance);
        foreach (var projectPath in projectPaths)
        {
            var projectDirectory = Path.GetDirectoryName(Path.GetFullPath(Path.Join(repoRootPath, projectPath)))!;
            string?[] nonProjectFiles =
            [
                MSBuildHelper.TryGetGlobalJsonPath(repoRootPath, projectDirectory, out var globalJsonPath) ? globalJsonPath : null,
                MSBuildHelper.TryGetDotNetToolsJsonPath(repoRootPath, projectDirectory, out var dotNetToolsJsonPath) ? dotNetToolsJsonPath : null,
            ];
            foreach (var nonProjectFile in nonProjectFiles.OfType<string>())
            {
                var fullPath = Path.GetFullPath(nonProjectFile);
                if (!fileContents.ContainsKey(fullPath))
                {
                    fileContents[fullPath] = await File.ReadAllBytesAsync(fullPath);
                }
            }
        }

        return fileContents;
    }

    private static async Task RestoreFileContentsAsync(Dictionary<string, byte[]> fileContents)
    {
        foreach (var (fullPath, originalContents) in fileContents)
        {
            var currentContents = await File.ReadAllBytesAsync(fullPath);
            if (!currentContents.AsSpan().SequenceEqual(originalContents))
            {
                await File.WriteAllBytesAsync(fullPath, originalContents);
            }
        }
    }

    private static Dictionary<string, HashSet<string>> GetFilesByDependency(WorkspaceDiscoveryResult discoveryResult)
    {
        var filesByDependency = new Dictionary<string, HashSet<string>>(StringComparer.OrdinalIgnoreCase);
        void AddFiles(ImmutableArray<Dependency> dependencies, IEnumerable<string> directoryRelativePaths)
        {
            var files = directoryRelativePaths
                .Select(f => Path.Join(discoveryResult.Path, f).FullyNormalizedRootedPath())
                .ToArray();
            foreach (var dependency in dependencies)
            {
                filesByDependency.GetOrAdd(dependency.Name, () => new HashSet<string>(StringComparer.OrdinalIgnoreCase)).UnionWith(files);
            }
        }

        foreach (var project in discoveryResult.Projects)
        {
            var projectDirectory = Path.GetDirectoryName(project.FilePath);
            AddFiles(project.Dependencies, [project.FilePath, .. project.ImportedFiles.Concat(project.AdditionalFiles).Select(f => Path.Join(projectDirectory, f))]);
        }

        if (discoveryResult.GlobalJson is not null)
        {
            AddFiles(discoveryResult.GlobalJson.Dependencies, [discoveryResult.GlobalJson.FilePath]);
        }

        if (discoveryResult.DotNetToolsJson is not null)
        {
            AddFiles(discoveryResult.DotNetToolsJson.Dependencies, [discoveryResult.DotNetToolsJson.FilePath]);
        }

        return filesByDependency;
    }

    /// <summary>
    /// One of the job's directories, with the updates to look for in it. <paramref name="UpdatableFiles"/> are all of
    /// the project and tool files that discovery found dependencies in, whether or not they're in the group.
    /// <paramref name="FilesByDependency"/> are the files, including imported ones, of the projects that have each dependency.
    /// </summary>
    private sealed record DirectoryRefresh(
        string Directory,
        WorkspaceDiscoveryResult DiscoveryResult,
        UpdatedDependencyList UpdatedDependencyList,
        ImmutableSortedDictionary<string, ImmutableArray<(string ProjectPath, Dependency Dependency)>> GroupUpdateOperations,
        ImmutableHashSet<string> UpdatableFiles,
        IReadOnlyDictionary<string, HashSet<string>> FilesByDependency);

    private sealed record MemberUpdate(List<UpdateOperationBase> Operations, List<ReportedDependency> Dependencies);

    /// <summary>
    /// The contents of the files that a joining dependency's updates can edit, saved for each directory just before the
    /// updater first runs there, so that its edits in every directory can be undone.
    /// </summary>
    private sealed class JoiningMemberSnapshot(DirectoryInfo originalRepoContentsPath, DirectoryInfo repoContentsPath, HashSet<string> initialFiles, ILogger logger)
    {
        private readonly Stack<(ModifiedFilesTracker Tracker, Dictionary<string, byte[]> NonProjectFiles)> _directories = new();

        public async Task AddDirectoryAsync(WorkspaceDiscoveryResult discoveryResult, IEnumerable<string> projectPaths)
        {
            // The snapshot covers the files that exist now, including any that discovery or an earlier update created,
            // so that a skipped dependency's edits to them are undone too. The trackers that report the pull request's
            // files keep the list from before discovery, so files created since then stay out of it. Only the files
            // this directory's discovery lists are checked again, because those are the only ones a tracker follows.
            var currentFiles = ModifiedFilesTracker.AddExistingDiscoveredFiles(repoContentsPath, discoveryResult, initialFiles);
            var tracker = new ModifiedFilesTracker(originalRepoContentsPath, currentFiles, logger);
            await tracker.StartTrackingAsync(discoveryResult);
            var nonProjectFiles = await ReadProjectNonProjectFilesAsync(repoContentsPath.FullName, projectPaths);
            _directories.Push((tracker, nonProjectFiles));
        }

        public async Task RestoreAsync()
        {
            // A file that several directories share was saved for the later ones with the earlier ones' edits in it, so
            // the most recent contents are restored first and the oldest last.
            while (_directories.TryPop(out var directory))
            {
                await directory.Tracker.StopTrackingAsync(restoreOriginalContents: true);
                await RestoreFileContentsAsync(directory.NonProjectFiles);
            }
        }
    }
}
