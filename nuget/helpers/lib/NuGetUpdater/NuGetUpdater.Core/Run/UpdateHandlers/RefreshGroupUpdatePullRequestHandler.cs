using System.Collections.Immutable;

using NuGet.Versioning;

using NuGetUpdater.Core.Run.ApiModel;
using NuGetUpdater.Core.Updater;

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
        bool IsEligibleNewMember(Dependency dependency, string directory) =>
            creationJob.IsUpdatePermitted(dependency) &&
            !job.IsDependencyInOtherGroupPullRequest(dependency.Name, directory, group.Name);

        var updateOperationsPerformed = new List<UpdateOperationBase>();
        var updatedDependencies = new List<ReportedDependency>();
        var updatedDependenciesWithDirectories = new List<ReportedDependencyWithDirectory>();
        var allUpdatedDependencyFiles = ImmutableArray.Create<DependencyFile>();
        var updatedGroupDirectories = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var initialFiles = ModifiedFilesTracker.GetInitiallyExistingFiles(repoContentsPath);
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
                .ToDictionary(g => g.Key, g => g.ToArray(), StringComparer.OrdinalIgnoreCase);
            logger.Info($"Updating dependencies: {string.Join(", ", groupedUpdateOperationsToPerform.Select(g => g.Key).Distinct().OrderBy(d => d, StringComparer.OrdinalIgnoreCase))}");

            var tracker = new ModifiedFilesTracker(originalRepoContentsPath, initialFiles, logger);
            await tracker.StartTrackingAsync(discoveryResult);
            foreach (var dependencyGroupToUpdate in groupedUpdateOperationsToPerform)
            {
                var dependencyName = dependencyGroupToUpdate.Key;
                var relevantDependenciesToUpdate = dependencyGroupToUpdate.Value
                    .Where(o => !job.IsDependencyIgnoredByNameOnly(o.Dependency.Name))
                    .Where(o => jobDependencies.Contains(o.Dependency.Name) || IsEligibleNewMember(o.Dependency, directory))
                    .Select(o => (o.ProjectPath, o.Dependency, RunWorker.GetDependencyInfo(job, o.Dependency, groupMatchers: [groupMatcher], allowCooldown: true)))
                    .ToArray();

                foreach (var (projectPath, dependency, dependencyInfo) in relevantDependenciesToUpdate)
                {
                    // An error on a dependency already in the pull request stops the refresh, so the pull request
                    // isn't replaced by one without it. A dependency that would only be joining is skipped instead,
                    // so it doesn't hold up the dependencies already in the pull request.
                    var isNewMember = !jobDependencies.Contains(dependency.Name);
                    var analysisResult = await analyzeWorker.RunAsync(repoContentsPath.FullName, discoveryResult, dependencyInfo);
                    if (analysisResult.Error is not null)
                    {
                        logger.Error($"Error analyzing {dependency.Name} in {projectPath}: {analysisResult.Error.GetReport()}");
                        await apiHandler.RecordUpdateJobError(analysisResult.Error, logger);
                        if (isNewMember)
                        {
                            continue;
                        }

                        return;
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

                    logger.Info($"Attempting update of {dependency.Name} from {dependency.Version} to {analysisResult.UpdatedVersion} for {projectPath}.");
                    var projectDiscovery = discoveryResult.GetProjectDiscoveryFromPath(projectPath);

                    // a failed update of a joining dependency may leave partial edits; this lets them be undone
                    ModifiedFilesTracker? newMemberTracker = null;
                    if (isNewMember)
                    {
                        newMemberTracker = new ModifiedFilesTracker(originalRepoContentsPath, initialFiles, logger);
                        await newMemberTracker.StartTrackingAsync(discoveryResult);
                    }

                    var updaterResult = await updaterWorker.RunAsync(repoContentsPath.FullName, projectPath, dependency.Name, dependency.Version!, analysisResult.UpdatedVersion, dependency.IsTopLevel);
                    if (updaterResult.Error is not null)
                    {
                        logger.Error($"Error updating {dependency.Name} in {projectPath}: {updaterResult.Error.GetReport()}");
                        await apiHandler.RecordUpdateJobError(updaterResult.Error, logger);
                        if (newMemberTracker is not null)
                        {
                            await newMemberTracker.StopTrackingAsync(restoreOriginalContents: true);
                            continue;
                        }

                        return;
                    }

                    if (updaterResult.UpdateOperations.Length == 0)
                    {
                        logger.Info($"Performed no updates for {dependency.Name} in {projectPath}, but no error reported.");
                        continue;
                    }

                    var patchedUpdateOperations = RunWorker.PatchInOldVersions(updaterResult.UpdateOperations, projectDiscovery);
                    var updatedDependenciesForThis = patchedUpdateOperations
                        .Select(o => o.ToReportedDependency(projectPath, updatedDependencyList.Dependencies, analysisResult.UpdatedDependencies))
                        .ToArray();

                    updatedDependencies.AddRange(updatedDependenciesForThis);
                    updatedDependenciesWithDirectories.AddRange(updatedDependenciesForThis.Select(d => ReportedDependencyWithDirectory.From(d, directory)));
                    updateOperationsPerformed.AddRange(patchedUpdateOperations);
                    updatedGroupDirectories.Add(directory);
                    foreach (var o in patchedUpdateOperations)
                    {
                        logger.Info($"Update operation performed: {o.GetReport(includeFileNames: true)}");
                    }
                }
            }

            var updatedDependencyFiles = await tracker.StopTrackingAsync();
            allUpdatedDependencyFiles = ModifiedFilesTracker.MergeUpdatedFileSet(allUpdatedDependencyFiles, updatedDependencyFiles);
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
        var updatedDependencyNames = updatedDependenciesWithDirectories
            .Select(d => d.Name)
            .ToHashSet(StringComparer.OrdinalIgnoreCase);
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
            if (existingPrButDifferent is not null || dependenciesChanged)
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
}
