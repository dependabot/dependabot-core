using System.Collections.Immutable;

using NuGet.Versioning;

using NuGetUpdater.Core.Analyze;
using NuGetUpdater.Core.Discover;
using NuGetUpdater.Core.Run.ApiModel;
using NuGetUpdater.Core.Run.UpdateHandlers;
using NuGetUpdater.Core.Updater;

using Xunit;

namespace NuGetUpdater.Core.Test.Run.UpdateHandlers;

public class RefreshGroupUpdatePullRequestHandlerTests : UpdateHandlersTestsBase
{
    [Fact]
    public async Task ClosesObsoleteAggregatePullRequestForDependencyNameParent()
    {
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [
                    new()
                    {
                        Name = "parent",
                        Rules = new()
                        {
                            ["patterns"] = new[] { "*" },
                            ["group-by"] = "dependency-name",
                        },
                    },
                ],
                DependencyGroupToRefresh = "parent",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "parent",
                        Dependencies = [
                            new()
                            {
                                DependencyName = "Some.Dependency",
                                DependencyVersion = NuGetVersion.Parse("1.0.0"),
                            },
                        ],
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [],
            discoveryWorker: TestDiscoveryWorker.FromResults(),
            analyzeWorker: TestAnalyzeWorker.FromResults(),
            updaterWorker: TestUpdaterWorker.FromResults(),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                new IncrementMetric()
                {
                    Metric = "updater.started",
                    Tags = new() { ["operation"] = "update_version_group_pr" },
                },
                new ClosePullRequest()
                {
                    DependencyNames = ["Some.Dependency"],
                    Reason = "update_no_longer_possible",
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task GeneratesUpdatePullRequestForDependencyNameSubgroup()
    {
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [
                    new()
                    {
                        Name = "parent",
                        Rules = new()
                        {
                            ["patterns"] = new[] { "*" },
                            ["group-by"] = "dependency-name",
                        },
                    },
                ],
                DependencyGroupToRefresh = "parent/Some.Dependency",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "parent/Some.Dependency",
                        Dependencies = [
                            new()
                            {
                                DependencyName = "Some.Dependency",
                                DependencyVersion = NuGetVersion.Parse("2.0.0"),
                            },
                        ],
                    },
                ],
                Source = CreateJobSource("/src1", "/src2"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src1/project.csproj", "initial contents"),
                ("src2/project.csproj", "initial contents"),
            ],
            discoveryWorker: TestDiscoveryWorker.FromResults(
                ("/src1", new WorkspaceDiscoveryResult()
                {
                    Path = "/src1",
                    Projects = [
                        new()
                        {
                            FilePath = "project.csproj",
                            Dependencies = [
                                new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                                new("Other.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        },
                    ],
                }),
                ("/src2", new WorkspaceDiscoveryResult()
                {
                    Path = "/src2",
                    Projects = [
                        new()
                        {
                            FilePath = "project.csproj",
                            Dependencies = [
                                new("some.dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        },
                    ],
                })
            ),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                Assert.Equal("Some.Dependency", dependencyInfo.Name, ignoreCase: true);
                return Task.FromResult(new AnalysisResult()
                {
                    CanUpdate = true,
                    UpdatedVersion = "2.0.0",
                    UpdatedDependencies = [],
                });
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");
                return new UpdateOperationResult()
                {
                    UpdateOperations = [
                        new DirectUpdate()
                        {
                            DependencyName = input.Item3,
                            NewVersion = NuGetVersion.Parse("2.0.0"),
                            UpdatedFiles = [workspacePath],
                        },
                    ],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                new IncrementMetric()
                {
                    Metric = "updater.started",
                    Tags = new() { ["operation"] = "update_version_group_pr" },
                },
                new UpdatedDependencyList()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "Other.Dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new()
                                {
                                    Requirement = "1.0.0",
                                    File = "/src1/project.csproj",
                                    Groups = ["dependencies"],
                                },
                            ],
                        },
                        new()
                        {
                            Name = "Some.Dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new()
                                {
                                    Requirement = "1.0.0",
                                    File = "/src1/project.csproj",
                                    Groups = ["dependencies"],
                                },
                            ],
                        },
                    ],
                    DependencyFiles = ["/src1/project.csproj"],
                },
                new UpdatedDependencyList()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "some.dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new()
                                {
                                    Requirement = "1.0.0",
                                    File = "/src2/project.csproj",
                                    Groups = ["dependencies"],
                                },
                            ],
                        },
                    ],
                    DependencyFiles = ["/src2/project.csproj"],
                },
                new UpdatePullRequest()
                {
                    DependencyNames = ["Some.Dependency"],
                    DependencyGroup = "parent/Some.Dependency",
                    UpdatedDependencyFiles = [
                        new()
                        {
                            Directory = "/src1",
                            Name = "project.csproj",
                            Content = "updated contents",
                        },
                        new()
                        {
                            Directory = "/src2",
                            Name = "project.csproj",
                            Content = "updated contents",
                        },
                    ],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task GeneratesUpdatePullRequest()
    {
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group", Rules = new() { ["patterns"] = new[] { "Some.Dependency" } } }], // Unrelated.Dependency is outside the group
                DependencyGroupToRefresh = "test_group",
                ExistingPullRequests = [new() { Dependencies = [new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0") }] }],
                Source = CreateJobSource("/src1", "/src2"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src1/project1.csproj", "initial contents"),
                ("src2/project2.csproj", "initial contents"),
            ],
            discoveryWorker: TestDiscoveryWorker.FromResults(
                ("/src1", new WorkspaceDiscoveryResult()
                {
                    Path = "/src1",
                    Projects = [
                        new()
                        {
                            FilePath = "project1.csproj",
                            Dependencies = [
                                new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                                new("Unrelated.Dependency", "3.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        }
                    ],
                }),
                ("/src2", new WorkspaceDiscoveryResult()
                {
                    Path = "/src2",
                    Projects = [
                        new()
                        {
                            FilePath = "project2.csproj",
                            Dependencies = [
                                new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                                new("Unrelated.Dependency", "3.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        }
                    ],
                })
            ),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var repoRoot = input.Item1;
                var discovery = input.Item2;
                var dependencyInfo = input.Item3;
                if (dependencyInfo.Name != "Some.Dependency")
                {
                    throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}");
                }

                return Task.FromResult(new AnalysisResult()
                {
                    CanUpdate = true,
                    UpdatedVersion = "2.0.0",
                    UpdatedDependencies = [],
                });
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var previousVersion = input.Item4;
                var newVersion = input.Item5;
                var isTopLevel = input.Item6;

                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");

                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = "Some.Dependency", NewVersion = NuGetVersion.Parse("2.0.0"), UpdatedFiles = [workspacePath] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                new IncrementMetric()
                {
                    Metric = "updater.started",
                    Tags = new()
                    {
                        ["operation"] = "update_version_group_pr",
                    }
                },
                // for `/src1`
                new UpdatedDependencyList()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "Some.Dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new() { Requirement = "1.0.0", File = "/src1/project1.csproj", Groups = ["dependencies"] },
                            ],
                        },
                        new()
                        {
                            Name = "Unrelated.Dependency",
                            Version = "3.0.0",
                            Requirements = [
                                new() { Requirement = "3.0.0", File = "/src1/project1.csproj", Groups = ["dependencies"] },
                            ],
                        },
                    ],
                    DependencyFiles = ["/src1/project1.csproj"],
                },
                // for `/src2`
                new UpdatedDependencyList()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "Some.Dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new() { Requirement = "1.0.0", File = "/src2/project2.csproj", Groups = ["dependencies"] },
                            ],
                        },
                        new()
                        {
                            Name = "Unrelated.Dependency",
                            Version = "3.0.0",
                            Requirements = [
                                new() { Requirement = "3.0.0", File = "/src2/project2.csproj", Groups = ["dependencies"] },
                            ],
                        },
                    ],
                    DependencyFiles = ["/src2/project2.csproj"],
                },
                new UpdatePullRequest()
                {
                    DependencyNames = ["Some.Dependency"],
                    DependencyGroup = "test_group",
                    UpdatedDependencyFiles = [
                        new()
                        {
                            Directory = "/src1",
                            Name = "project1.csproj",
                            Content = "updated contents",
                        },
                        new()
                        {
                            Directory = "/src2",
                            Name = "project2.csproj",
                            Content = "updated contents",
                        }
                    ],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task GeneratesUpdatePullRequest_FirstUpdateDidNothingSecondUpdateSucceeded()
    {
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group", Rules = new() { ["patterns"] = new[] { "Some.Dependency" } } }], // Unrelated.Dependency is outside the group
                DependencyGroupToRefresh = "test_group",
                ExistingPullRequests = [new() { Dependencies = [new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0") }] }],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project1.csproj", "initial contents"),
                ("src/project2.csproj", "initial contents"),
            ],
            discoveryWorker: TestDiscoveryWorker.FromResults(
                ("/src", new WorkspaceDiscoveryResult()
                {
                    Path = "/src",
                    Projects = [
                        new()
                        {
                            FilePath = "project1.csproj",
                            Dependencies = [
                                new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                                new("Unrelated.Dependency", "3.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        },
                        new()
                        {
                            FilePath = "project2.csproj",
                            Dependencies = [
                                new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                                new("Unrelated.Dependency", "3.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        },
                    ],
                })
            ),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var repoRoot = input.Item1;
                var discovery = input.Item2;
                var dependencyInfo = input.Item3;
                if (dependencyInfo.Name != "Some.Dependency")
                {
                    throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}");
                }

                return Task.FromResult(new AnalysisResult()
                {
                    CanUpdate = true,
                    UpdatedVersion = "2.0.0",
                    UpdatedDependencies = [],
                });
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var previousVersion = input.Item4;
                var newVersion = input.Item5;
                var isTopLevel = input.Item6;

                ImmutableArray<UpdateOperationBase> updateOperations = [];
                if (workspacePath.EndsWith("project2.csproj"))
                {
                    // only report an update performed on the second project
                    updateOperations = [new DirectUpdate() { DependencyName = "Some.Dependency", NewVersion = NuGetVersion.Parse("2.0.0"), UpdatedFiles = ["/src/project2.csproj"] }];
                    await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");
                }

                return new UpdateOperationResult()
                {
                    UpdateOperations = updateOperations,
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                new IncrementMetric()
                {
                    Metric = "updater.started",
                    Tags = new()
                    {
                        ["operation"] = "update_version_group_pr",
                    }
                },
                new UpdatedDependencyList()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "Some.Dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new() { Requirement = "1.0.0", File = "/src/project1.csproj", Groups = ["dependencies"] },
                            ],
                        },
                        new()
                        {
                            Name = "Unrelated.Dependency",
                            Version = "3.0.0",
                            Requirements = [
                                new() { Requirement = "3.0.0", File = "/src/project1.csproj", Groups = ["dependencies"] },
                            ],
                        },
                        new()
                        {
                            Name = "Some.Dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new() { Requirement = "1.0.0", File = "/src/project2.csproj", Groups = ["dependencies"] },
                            ],
                        },
                        new()
                        {
                            Name = "Unrelated.Dependency",
                            Version = "3.0.0",
                            Requirements = [
                                new() { Requirement = "3.0.0", File = "/src/project2.csproj", Groups = ["dependencies"] },
                            ],
                        },
                    ],
                    DependencyFiles = ["/src/project1.csproj", "/src/project2.csproj"],
                },
                new UpdatePullRequest()
                {
                    DependencyNames = ["Some.Dependency"],
                    DependencyGroup = "test_group",
                    UpdatedDependencyFiles = [
                        new()
                        {
                            Directory = "/src",
                            Name = "project2.csproj",
                            Content = "updated contents",
                        }
                    ],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task GeneratesUpdatePullRequest_FirstDependencyNotAbleToUpdate()
    {
        var responseNumber = 0; // used to track which request was sent
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group", Rules = new() { ["patterns"] = new[] { "Some.Dependency" } } }], // Unrelated.Dependency is outside the group
                DependencyGroupToRefresh = "test_group",
                ExistingPullRequests = [new() { Dependencies = [new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0") }] }],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project1.csproj", "initial contents"),
                ("src/project2.csproj", "initial contents"),
            ],
            discoveryWorker: TestDiscoveryWorker.FromResults(
                ("/src", new WorkspaceDiscoveryResult()
                {
                    Path = "/src",
                    Projects = [
                        new()
                        {
                            FilePath = "project1.csproj",
                            Dependencies = [
                                new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                                new("Unrelated.Dependency", "3.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        },
                        new()
                        {
                            FilePath = "project2.csproj",
                            Dependencies = [
                                new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                                new("Unrelated.Dependency", "3.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        },
                    ],
                })
            ),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var repoRoot = input.Item1;
                var discovery = input.Item2;
                var dependencyInfo = input.Item3;
                if (dependencyInfo.Name != "Some.Dependency")
                {
                    throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}");
                }

                AnalysisResult result = responseNumber == 0
                    ? new() { CanUpdate = false, UpdatedVersion = "1.0.0", UpdatedDependencies = [] }
                    : new() { CanUpdate = true, UpdatedVersion = "2.0.0", UpdatedDependencies = [] };
                responseNumber++;

                return Task.FromResult(result);
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var previousVersion = input.Item4;
                var newVersion = input.Item5;
                var isTopLevel = input.Item6;

                ImmutableArray<UpdateOperationBase> updateOperations = [];
                if (workspacePath.EndsWith("project2.csproj"))
                {
                    // only report an update performed on the second project
                    updateOperations = [new DirectUpdate() { DependencyName = "Some.Dependency", NewVersion = NuGetVersion.Parse("2.0.0"), UpdatedFiles = ["/src/project2.csproj"] }];
                    await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");
                }

                return new UpdateOperationResult()
                {
                    UpdateOperations = updateOperations,
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                new IncrementMetric()
                {
                    Metric = "updater.started",
                    Tags = new()
                    {
                        ["operation"] = "update_version_group_pr",
                    }
                },
                new UpdatedDependencyList()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "Some.Dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new() { Requirement = "1.0.0", File = "/src/project1.csproj", Groups = ["dependencies"] },
                            ],
                        },
                        new()
                        {
                            Name = "Unrelated.Dependency",
                            Version = "3.0.0",
                            Requirements = [
                                new() { Requirement = "3.0.0", File = "/src/project1.csproj", Groups = ["dependencies"] },
                            ],
                        },
                        new()
                        {
                            Name = "Some.Dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new() { Requirement = "1.0.0", File = "/src/project2.csproj", Groups = ["dependencies"] },
                            ],
                        },
                        new()
                        {
                            Name = "Unrelated.Dependency",
                            Version = "3.0.0",
                            Requirements = [
                                new() { Requirement = "3.0.0", File = "/src/project2.csproj", Groups = ["dependencies"] },
                            ],
                        },
                    ],
                    DependencyFiles = ["/src/project1.csproj", "/src/project2.csproj"],
                },
                new UpdatePullRequest()
                {
                    DependencyNames = ["Some.Dependency"],
                    DependencyGroup = "test_group",
                    UpdatedDependencyFiles = [
                        new()
                        {
                            Directory = "/src",
                            Name = "project2.csproj",
                            Content = "updated contents",
                        }
                    ],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task GeneratesClosePullRequest_UpdateNoLongerPossible()
    {
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingPullRequests = [new() { Dependencies = [new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0") }] }],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TestDiscoveryWorker.FromResults(
                ("/src", new WorkspaceDiscoveryResult()
                {
                    Path = "/src",
                    Projects = [
                        new()
                        {
                            FilePath = "project.csproj",
                            Dependencies = [
                                new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        }
                    ],
                })
            ),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var repoRoot = input.Item1;
                var discovery = input.Item2;
                var dependencyInfo = input.Item3;
                if (dependencyInfo.Name != "Some.Dependency")
                {
                    throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}");
                }

                return Task.FromResult(new AnalysisResult()
                {
                    CanUpdate = false,
                    UpdatedVersion = "1.0.0",
                    UpdatedDependencies = [],
                });
            }),
            updaterWorker: new TestUpdaterWorker(input => throw new NotImplementedException("test shouldn't get this far")),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                new IncrementMetric()
                {
                    Metric = "updater.started",
                    Tags = new()
                    {
                        ["operation"] = "update_version_group_pr",
                    }
                },
                new UpdatedDependencyList()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "Some.Dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new() { Requirement = "1.0.0", File = "/src/project.csproj", Groups = ["dependencies"] },
                            ],
                        }
                    ],
                    DependencyFiles = ["/src/project.csproj"],
                },
                new ClosePullRequest() { DependencyNames = ["Some.Dependency"], Reason = "update_no_longer_possible" },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task RecreatesPullRequest()
    {
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency", "Some.Other.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingPullRequests = [
                    new()
                    {
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0") },
                            new() { DependencyName = "Some.Other.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0") },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TestDiscoveryWorker.FromResults(
                ("/src", new WorkspaceDiscoveryResult()
                {
                    Path = "/src",
                    Projects = [
                        new()
                        {
                            FilePath = "project.csproj",
                            Dependencies = [
                                new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                                new("Some.Other.Dependency", "3.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        }
                    ],
                })
            ),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var repoRoot = input.Item1;
                var discovery = input.Item2;
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.1",
                    "Some.Other.Dependency" => "4.0.1",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };

                return Task.FromResult(new AnalysisResult()
                {
                    CanUpdate = true,
                    UpdatedVersion = updatedVersion,
                    UpdatedDependencies = [],
                });
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var previousVersion = input.Item4;
                var newVersion = input.Item5;
                var isTopLevel = input.Item6;

                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");

                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/src/project.csproj"] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                new IncrementMetric()
                {
                    Metric = "updater.started",
                    Tags = new()
                    {
                        ["operation"] = "update_version_group_pr",
                    }
                },
                new UpdatedDependencyList()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "Some.Dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new() { Requirement = "1.0.0", File = "/src/project.csproj", Groups = ["dependencies"] },
                            ],
                        },
                        new()
                        {
                            Name = "Some.Other.Dependency",
                            Version = "3.0.0",
                            Requirements = [
                                new() { Requirement = "3.0.0", File = "/src/project.csproj", Groups = ["dependencies"] },
                            ],
                        }
                    ],
                    DependencyFiles = ["/src/project.csproj"],
                },
                new ClosePullRequest() { DependencyNames = ["Some.Dependency", "Some.Other.Dependency"], Reason = "dependencies_changed" },
                new CreatePullRequest()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "Some.Dependency",
                            Directory = "/src",
                            Version = "2.0.1",
                            Requirements = [
                                new() { Requirement = "2.0.1", File = "/src/project.csproj", Groups = ["dependencies"], Source = new() { SourceUrl = null } },
                            ],
                            PreviousVersion = "1.0.0",
                            PreviousRequirements = [
                                new() { Requirement = "1.0.0", File = "/src/project.csproj", Groups = ["dependencies"] },
                            ],
                        },
                        new()
                        {
                            Name = "Some.Other.Dependency",
                            Directory = "/src",
                            Version = "4.0.1",
                            Requirements = [
                                new() { Requirement = "4.0.1", File = "/src/project.csproj", Groups = ["dependencies"], Source = new() { SourceUrl = null } },
                            ],
                            PreviousVersion = "3.0.0",
                            PreviousRequirements = [
                                new() { Requirement = "3.0.0", File = "/src/project.csproj", Groups = ["dependencies"] },
                            ],
                        }
                    ],
                    UpdatedDependencyFiles = [
                        new()
                        {
                            Directory = "/src",
                            Name = "project.csproj",
                            Content = "updated contents",
                        }
                    ],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                    DependencyGroup = "test_group",
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task ClosesPullRequestWhenRefreshedDependenciesChange()
    {
        // the pull request being refreshed updates two dependencies, but one of them is already current on the base
        // branch; the replacement pull request only has the other one, so the original has to be closed instead of
        // being left open next to it
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency", "Some.Other.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                            new() { DependencyName = "Some.Other.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TestDiscoveryWorker.FromResults(
                ("/src", new WorkspaceDiscoveryResult()
                {
                    Path = "/src",
                    Projects = [
                        new()
                        {
                            FilePath = "project.csproj",
                            Dependencies = [
                                new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                                new("Some.Other.Dependency", "4.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        }
                    ],
                })
            ),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                AnalysisResult result = dependencyInfo.Name switch
                {
                    "Some.Dependency" => new() { CanUpdate = true, UpdatedVersion = "2.0.1", UpdatedDependencies = [] },
                    "Some.Other.Dependency" => new() { CanUpdate = false, UpdatedVersion = "4.0.0", UpdatedDependencies = [] },
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(result);
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var newVersion = input.Item5;

                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");

                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/src/project.csproj"] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                new IncrementMetric()
                {
                    Metric = "updater.started",
                    Tags = new()
                    {
                        ["operation"] = "update_version_group_pr",
                    }
                },
                new UpdatedDependencyList()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "Some.Dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new() { Requirement = "1.0.0", File = "/src/project.csproj", Groups = ["dependencies"] },
                            ],
                        },
                        new()
                        {
                            Name = "Some.Other.Dependency",
                            Version = "4.0.0",
                            Requirements = [
                                new() { Requirement = "4.0.0", File = "/src/project.csproj", Groups = ["dependencies"] },
                            ],
                        }
                    ],
                    DependencyFiles = ["/src/project.csproj"],
                },
                new ClosePullRequest() { DependencyNames = ["Some.Dependency", "Some.Other.Dependency"], Reason = "dependencies_changed" },
                new CreatePullRequest()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "Some.Dependency",
                            Directory = "/src",
                            Version = "2.0.1",
                            Requirements = [
                                new() { Requirement = "2.0.1", File = "/src/project.csproj", Groups = ["dependencies"], Source = new() { SourceUrl = null } },
                            ],
                            PreviousVersion = "1.0.0",
                            PreviousRequirements = [
                                new() { Requirement = "1.0.0", File = "/src/project.csproj", Groups = ["dependencies"] },
                            ],
                        },
                    ],
                    UpdatedDependencyFiles = [
                        new()
                        {
                            Directory = "/src",
                            Name = "project.csproj",
                            Content = "updated contents",
                        }
                    ],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                    DependencyGroup = "test_group",
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task AddsNewlyUpdatableGroupMemberWhenRefreshing()
    {
        // the open group pull request only has Some.Dependency, but Some.Other.Dependency has since become updatable;
        // no new group pull request is raised while this one is open, so the refresh has to pick it up
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TwoDependencyDiscovery("3.0.0"),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    "Some.Other.Dependency" => "4.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: SuccessfulUpdater(),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("3.0.0"),
                new ClosePullRequest() { DependencyNames = ["Some.Dependency"], Reason = "dependencies_changed" },
                new CreatePullRequest()
                {
                    Dependencies = [
                        UpdatedDependency("Some.Dependency", "1.0.0", "2.0.0"),
                        UpdatedDependency("Some.Other.Dependency", "3.0.0", "4.0.0"),
                    ],
                    UpdatedDependencyFiles = [UpdatedProjectFile],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                    DependencyGroup = "test_group",
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task UpdaterErrorLeavesPullRequestInPlace()
    {
        // Some.Other.Dependency still needs its update but the updater failed on it; replacing the pull request with
        // one that only has Some.Dependency would drop it, so the refresh stops instead
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency", "Some.Other.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                            new() { DependencyName = "Some.Other.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TwoDependencyDiscovery("3.0.0"),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    "Some.Other.Dependency" => "4.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var newVersion = input.Item5;
                if (dependencyName == "Some.Other.Dependency")
                {
                    return new UpdateOperationResult() { UpdateOperations = [], Error = new UpdateNotPossible([dependencyName]) };
                }

                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");
                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/src/project.csproj"] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("3.0.0"),
                new UpdateNotPossible(["Some.Other.Dependency"]),
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task ChangedDependenciesReplacePullRequestEvenWhenAnotherPullRequestMatches()
    {
        // the group pull request had both dependencies, but Some.Other.Dependency is already current; another open
        // pull request happens to have Some.Dependency at the same version, which must not cause the group pull
        // request to be updated in place with only one of its two dependencies
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency", "Some.Other.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                            new() { DependencyName = "Some.Other.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                ExistingPullRequests = [
                    new()
                    {
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TwoDependencyDiscovery("4.0.0"),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                AnalysisResult result = dependencyInfo.Name switch
                {
                    "Some.Dependency" => new() { CanUpdate = true, UpdatedVersion = "2.0.0", UpdatedDependencies = [] },
                    "Some.Other.Dependency" => new() { CanUpdate = false, UpdatedVersion = "4.0.0", UpdatedDependencies = [] },
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(result);
            }),
            updaterWorker: SuccessfulUpdater(),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("4.0.0"),
                new ClosePullRequest() { DependencyNames = ["Some.Dependency", "Some.Other.Dependency"], Reason = "dependencies_changed" },
                new CreatePullRequest()
                {
                    Dependencies = [
                        UpdatedDependency("Some.Dependency", "1.0.0", "2.0.0"),
                    ],
                    UpdatedDependencyFiles = [UpdatedProjectFile],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                    DependencyGroup = "test_group",
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Theory]
    [InlineData("/src", null)]
    [InlineData("/src/client", "/src/client")] // root-directory resolution replaced /src/client with /src
    public async Task NewMemberInAnotherGroupsPullRequestIsNotAdded(string otherPullRequestDirectory, string? originalDirectory)
    {
        // Some.Other.Dependency matches this group too, but another group's open pull request already updates it, so
        // adding it here would put the same update in two pull requests
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                        ]
                    },
                    new()
                    {
                        DependencyGroupName = "other_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Other.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0"), Directory = otherPullRequestDirectory },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                RootDirectoriesByOriginalDirectory = originalDirectory is null
                    ? ImmutableDictionary<string, ImmutableArray<string>>.Empty
                    : ImmutableDictionary<string, ImmutableArray<string>>.Empty.Add(originalDirectory, ["/src"]),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TwoDependencyDiscovery("3.0.0"),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    // offered, so only the other group's pull request keeps it out
                    "Some.Other.Dependency" => "4.0.0",
                    "Some.Dependency" => "2.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: SuccessfulUpdater(),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("3.0.0"),
                UpdatedSomeDependencyPullRequest,
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task VulnerableNewMemberAllowedOnlyForSecurityUpdatesIsAdded()
    {
        // Some.Other.Dependency is only allowed for security updates and has just become vulnerable; a new group pull
        // request would have included it, so the refresh has to as well
        await TestAsync(
            job: new Job()
            {
                AllowedUpdates = [new() { UpdateType = UpdateType.Security }],
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                SecurityAdvisories = [new() { DependencyName = "Some.Other.Dependency", AffectedVersions = [Requirement.Parse("= 3.0.0")] }],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TwoDependencyDiscovery("3.0.0"),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    "Some.Other.Dependency" => "4.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: SuccessfulUpdater(),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("3.0.0"),
                new ClosePullRequest() { DependencyNames = ["Some.Dependency"], Reason = "dependencies_changed" },
                new CreatePullRequest()
                {
                    Dependencies = [
                        UpdatedDependency("Some.Dependency", "1.0.0", "2.0.0"),
                        UpdatedDependency("Some.Other.Dependency", "3.0.0", "4.0.0"),
                    ],
                    UpdatedDependencyFiles = [UpdatedProjectFile],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                    DependencyGroup = "test_group",
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task NewMemberErrorDoesNotStopRefresh(bool failDuringAnalysis)
    {
        // Some.Other.Dependency would be joining the pull request but fails; it's skipped, with any partial edits
        // undone, and the dependency already in the pull request is still refreshed
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TwoDependencyDiscovery("3.0.0"),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                AnalysisResult result = dependencyInfo.Name switch
                {
                    "Some.Dependency" => new() { CanUpdate = true, UpdatedVersion = "2.0.0", UpdatedDependencies = [] },
                    "Some.Other.Dependency" when failDuringAnalysis => new() { UpdatedVersion = "3.0.0", UpdatedDependencies = [], Error = new UpdateNotPossible(["Some.Other.Dependency"]) },
                    "Some.Other.Dependency" => new() { CanUpdate = true, UpdatedVersion = "4.0.0", UpdatedDependencies = [] },
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(result);
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var newVersion = input.Item5;
                if (dependencyName == "Some.Other.Dependency")
                {
                    await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "partially updated contents");
                    return new UpdateOperationResult() { UpdateOperations = [], Error = new UpdateNotPossible([dependencyName]) };
                }

                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");
                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/src/project.csproj"] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("3.0.0"),
                new UpdateNotPossible(["Some.Other.Dependency"]),
                UpdatedSomeDependencyPullRequest,
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task NewMemberFailingInALaterProjectIsDroppedFromEveryProject(bool failDuringAnalysis)
    {
        // Some.Other.Dependency would be joining the pull request; it updates project1 but fails in project2, so its
        // edit to project1 is undone as well and the pull request is refreshed with Some.Dependency alone
        var otherDependencyAnalyses = 0;
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project1.csproj", "initial contents"),
                ("src/project2.csproj", "initial contents"),
            ],
            discoveryWorker: TestDiscoveryWorker.FromResults(
                ("/src", new WorkspaceDiscoveryResult()
                {
                    Path = "/src",
                    Projects = [
                        new()
                        {
                            FilePath = "project1.csproj",
                            Dependencies = [
                                new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                                new("Some.Other.Dependency", "3.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        },
                        new()
                        {
                            FilePath = "project2.csproj",
                            Dependencies = [
                                new("Some.Other.Dependency", "3.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        },
                    ],
                })
            ),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                if (dependencyInfo.Name == "Some.Other.Dependency" && ++otherDependencyAnalyses == 2 && failDuringAnalysis)
                {
                    // the analysis for project2
                    return Task.FromResult(new AnalysisResult() { UpdatedVersion = "3.0.0", UpdatedDependencies = [], Error = new UpdateNotPossible(["Some.Other.Dependency"]) });
                }

                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    "Some.Other.Dependency" => "4.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var newVersion = input.Item5;
                if (dependencyName == "Some.Other.Dependency" && workspacePath.EndsWith("project2.csproj"))
                {
                    await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "partially updated contents");
                    return new UpdateOperationResult() { UpdateOperations = [], Error = new UpdateNotPossible([dependencyName]) };
                }

                var contents = dependencyName == "Some.Dependency" ? "updated contents" : "updated other contents";
                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), contents);
                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = [workspacePath] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                new UpdatedDependencyList()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "Some.Dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new() { Requirement = "1.0.0", File = "/src/project1.csproj", Groups = ["dependencies"] },
                            ],
                        },
                        new()
                        {
                            Name = "Some.Other.Dependency",
                            Version = "3.0.0",
                            Requirements = [
                                new() { Requirement = "3.0.0", File = "/src/project1.csproj", Groups = ["dependencies"] },
                            ],
                        },
                        new()
                        {
                            Name = "Some.Other.Dependency",
                            Version = "3.0.0",
                            Requirements = [
                                new() { Requirement = "3.0.0", File = "/src/project2.csproj", Groups = ["dependencies"] },
                            ],
                        },
                    ],
                    DependencyFiles = ["/src/project1.csproj", "/src/project2.csproj"],
                },
                new UpdateNotPossible(["Some.Other.Dependency"]),
                UpdatedSomeDependencyPullRequest with
                {
                    UpdatedDependencyFiles = [new() { Directory = "/src", Name = "project1.csproj", Content = "updated contents" }],
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ExistingMemberTheUpdaterSilentlySkipsLeavesPullRequestInPlace(bool updatedByAnotherDependency)
    {
        // The updater returns no operations and no error for Some.Other.Dependency, which is already in the pull
        // request. Unless Some.Dependency's update also moved it, it wasn't updated, so the pull request is left alone
        // rather than replaced with one that drops it, and the failure is reported. Discovery only runs again to check
        // its version when no update reported it.
        var discoveryCalls = 0;
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency", "Some.Other.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                            new() { DependencyName = "Some.Other.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: new TestDiscoveryWorker(input =>
            {
                discoveryCalls++;
                return TwoDependencyDiscovery("3.0.0").RunAsync(input.Item1, input.Item2);
            }),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    "Some.Other.Dependency" => "4.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                if (dependencyName == "Some.Other.Dependency")
                {
                    return new UpdateOperationResult() { UpdateOperations = [] };
                }

                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");
                ImmutableArray<UpdateOperationBase> updateOperations = [new DirectUpdate() { DependencyName = "Some.Dependency", NewVersion = NuGetVersion.Parse("2.0.0"), UpdatedFiles = ["/src/project.csproj"] }];
                if (updatedByAnotherDependency)
                {
                    updateOperations = updateOperations.Add(new PinnedUpdate() { DependencyName = "Some.Other.Dependency", NewVersion = NuGetVersion.Parse("4.0.0"), UpdatedFiles = ["/src/project.csproj"] });
                }

                return new UpdateOperationResult() { UpdateOperations = updateOperations };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: updatedByAnotherDependency
                ? [
                    UpdaterStarted,
                    TwoDependencyList("3.0.0"),
                    UpdatedSomeDependencyPullRequest with { DependencyNames = ["Some.Dependency", "Some.Other.Dependency"] },
                    new MarkAsProcessed("TEST-COMMIT-SHA"),
                ]
                : [
                    UpdaterStarted,
                    TwoDependencyList("3.0.0"),
                    new UpdateNotPossible(["Some.Other.Dependency"]),
                    new MarkAsProcessed("TEST-COMMIT-SHA"),
                ]
        );
        Assert.Equal(updatedByAnotherDependency ? 1 : 2, discoveryCalls);
    }

    [Fact]
    public async Task NewMemberWhoseUpdateChangesADependencyInAnotherGroupsPullRequestIsNotAdded()
    {
        // Some.Other.Dependency would be joining the pull request, but its update also pins Transitive.Dependency,
        // which another group's open pull request already updates, so it's left out and its edit is undone
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                        ]
                    },
                    new()
                    {
                        DependencyGroupName = "other_group",
                        Dependencies = [
                            new() { DependencyName = "Transitive.Dependency", DependencyVersion = NuGetVersion.Parse("5.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TwoDependencyDiscovery("3.0.0"),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    "Some.Other.Dependency" => "4.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var newVersion = input.Item5;
                if (dependencyName == "Some.Other.Dependency")
                {
                    await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated other contents");
                    return new UpdateOperationResult()
                    {
                        UpdateOperations = [
                            new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/src/project.csproj"] },
                            new PinnedUpdate() { DependencyName = "Transitive.Dependency", NewVersion = NuGetVersion.Parse("5.0.0"), UpdatedFiles = ["/src/project.csproj"] },
                        ],
                    };
                }

                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");
                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/src/project.csproj"] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("3.0.0"),
                UpdatedSomeDependencyPullRequest,
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task ExistingMembersAreUpdatedBeforeJoiningMembers()
    {
        // Another.Dependency would be joining the pull request and sorts before Some.Dependency, which is in it, and the
        // two updates can't both apply; Some.Dependency is updated first, so it's Another.Dependency that fails and is
        // left out, rather than Some.Dependency failing and stopping the refresh
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TestDiscoveryWorker.FromResults(
                ("/src", new WorkspaceDiscoveryResult()
                {
                    Path = "/src",
                    Projects = [
                        new()
                        {
                            FilePath = "project.csproj",
                            Dependencies = [
                                new("Another.Dependency", "3.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                                new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        }
                    ],
                })
            ),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    "Another.Dependency" => "4.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var newVersion = input.Item5;
                var projectPath = Path.Join(repoRoot, workspacePath);
                var currentContents = await File.ReadAllTextAsync(projectPath);
                var conflictingContents = dependencyName == "Some.Dependency" ? "updated other contents" : "updated contents";
                if (currentContents == conflictingContents)
                {
                    // the other dependency's update holds a shared dependency at a version this update can't use
                    await File.WriteAllTextAsync(projectPath, "partially updated contents");
                    return new UpdateOperationResult() { UpdateOperations = [], Error = new UpdateNotPossible([dependencyName]) };
                }

                await File.WriteAllTextAsync(projectPath, dependencyName == "Some.Dependency" ? "updated contents" : "updated other contents");
                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/src/project.csproj"] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                new UpdatedDependencyList()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "Another.Dependency",
                            Version = "3.0.0",
                            Requirements = [
                                new() { Requirement = "3.0.0", File = "/src/project.csproj", Groups = ["dependencies"] },
                            ],
                        },
                        new()
                        {
                            Name = "Some.Dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new() { Requirement = "1.0.0", File = "/src/project.csproj", Groups = ["dependencies"] },
                            ],
                        },
                    ],
                    DependencyFiles = ["/src/project.csproj"],
                },
                new UpdateNotPossible(["Another.Dependency"]),
                UpdatedSomeDependencyPullRequest,
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task DiscoveryErrorWhileCheckingASkippedExistingMemberIsReported()
    {
        // Some.Other.Dependency is already in the pull request and the updater does nothing for it, so discovery runs
        // again to check its version; that discovery fails, so its error is reported and the pull request is left alone
        var discoveryCalls = 0;
        var discoveryError = new DependencyFileNotParseable("/src/project.csproj");
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency", "Some.Other.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                            new() { DependencyName = "Some.Other.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: new TestDiscoveryWorker(async input =>
            {
                var result = await TwoDependencyDiscovery("3.0.0").RunAsync(input.Item1, input.Item2);
                return discoveryCalls++ == 0 ? result : result with { Error = discoveryError };
            }),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    "Some.Other.Dependency" => "4.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var newVersion = input.Item5;
                if (dependencyName == "Some.Other.Dependency")
                {
                    return new UpdateOperationResult() { UpdateOperations = [] };
                }

                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");
                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/src/project.csproj"] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("3.0.0"),
                discoveryError,
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
        Assert.Equal(2, discoveryCalls);
    }

    [Fact]
    public async Task NewMemberInAnotherGroupsPullRequestUnderAnUnrelatedRootIsAdded()
    {
        // the other group's pull request updates Some.Other.Dependency under /other/client, which resolved to /other,
        // not to this job's /src, so it doesn't stop Some.Other.Dependency joining here
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                        ]
                    },
                    new()
                    {
                        DependencyGroupName = "other_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Other.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0"), Directory = "/other/client" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                RootDirectoriesByOriginalDirectory = ImmutableDictionary<string, ImmutableArray<string>>.Empty
                    .Add("/src/client", ["/src"])
                    .Add("/other/client", ["/other"]),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TwoDependencyDiscovery("3.0.0"),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    "Some.Other.Dependency" => "4.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: SuccessfulUpdater(),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("3.0.0"),
                new ClosePullRequest() { DependencyNames = ["Some.Dependency"], Reason = "dependencies_changed" },
                new CreatePullRequest()
                {
                    Dependencies = [
                        UpdatedDependency("Some.Dependency", "1.0.0", "2.0.0"),
                        UpdatedDependency("Some.Other.Dependency", "3.0.0", "4.0.0"),
                    ],
                    UpdatedDependencyFiles = [UpdatedProjectFile],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                    DependencyGroup = "test_group",
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task NewMemberExceptionDoesNotStopRefresh(bool throwDuringAnalysis)
    {
        // the production workers can throw instead of returning an error; Some.Other.Dependency would only be joining,
        // so it's skipped, with the edit made before the throw undone, and the pull request is still refreshed
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TwoDependencyDiscovery("3.0.0"),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                AnalysisResult result = dependencyInfo.Name switch
                {
                    "Some.Dependency" => new() { CanUpdate = true, UpdatedVersion = "2.0.0", UpdatedDependencies = [] },
                    "Some.Other.Dependency" when throwDuringAnalysis => throw new InvalidOperationException("analysis failed"),
                    "Some.Other.Dependency" => new() { CanUpdate = true, UpdatedVersion = "4.0.0", UpdatedDependencies = [] },
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(result);
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var newVersion = input.Item5;
                if (dependencyName == "Some.Other.Dependency")
                {
                    await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "partially updated contents");
                    throw new InvalidOperationException("update failed");
                }

                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");
                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/src/project.csproj"] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("3.0.0"),
                UpdatedSomeDependencyPullRequest,
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task NewMemberFailureUndoesEditsToToolManifestDiscoveryDidNotReport()
    {
        // the updater finds .config/dotnet-tools.json from the project's directory, but discovery didn't report it (as
        // with a copy nearer the project than the job directory); Some.Dependency would only be joining, edits it, then
        // throws, and the edit is undone
        using var repoContents = new TemporaryDirectory();
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Other.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Other.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
                ("src/.config/dotnet-tools.json", "original tool manifest"),
            ],
            discoveryWorker: TwoDependencyDiscovery("3.0.0"),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    "Some.Other.Dependency" => "4.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var newVersion = input.Item5;
                var toolManifestPath = Path.Join(repoRoot, "src/.config/dotnet-tools.json");
                if (dependencyName == "Some.Dependency")
                {
                    await File.WriteAllTextAsync(toolManifestPath, "tool manifest with Some.Dependency 2.0.0");
                    throw new InvalidOperationException("update failed");
                }

                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");
                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/src/project.csproj"] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("3.0.0"),
                new UpdatePullRequest()
                {
                    DependencyNames = ["Some.Other.Dependency"],
                    DependencyGroup = "test_group",
                    UpdatedDependencyFiles = [UpdatedProjectFile],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ],
            repoContentsPath: repoContents.DirectoryPath
        );
        Assert.Equal("original tool manifest", await File.ReadAllTextAsync(Path.Join(repoContents.DirectoryPath, "src/.config/dotnet-tools.json"), TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task NewMemberFailureUndoesEditsToFileCreatedDuringDiscovery()
    {
        // discovery creates the project's imported generated.props; Some.Dependency would only be joining, edits it,
        // then throws, and the edit is undone
        using var repoContents = new TemporaryDirectory();
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Other.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Other.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: new TestDiscoveryWorker(async input =>
            {
                var generatedFilePath = Path.Join(input.Item1, "src/generated.props");
                if (!File.Exists(generatedFilePath))
                {
                    await File.WriteAllTextAsync(generatedFilePath, "generated contents");
                }

                return new WorkspaceDiscoveryResult()
                {
                    Path = "/src",
                    Projects = [
                        new()
                        {
                            FilePath = "project.csproj",
                            Dependencies = [
                                new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                                new("Some.Other.Dependency", "3.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = ["generated.props"],
                            AdditionalFiles = [],
                        }
                    ],
                };
            }),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    "Some.Other.Dependency" => "4.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var newVersion = input.Item5;
                var generatedFilePath = Path.Join(repoRoot, "src/generated.props");
                if (dependencyName == "Some.Dependency")
                {
                    await File.WriteAllTextAsync(generatedFilePath, "generated contents with Some.Dependency 2.0.0");
                    throw new InvalidOperationException("update failed");
                }

                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");
                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/src/project.csproj"] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("3.0.0"),
                new UpdatePullRequest()
                {
                    DependencyNames = ["Some.Other.Dependency"],
                    DependencyGroup = "test_group",
                    UpdatedDependencyFiles = [UpdatedProjectFile],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ],
            repoContentsPath: repoContents.DirectoryPath
        );
        Assert.Equal("generated contents", await File.ReadAllTextAsync(Path.Join(repoContents.DirectoryPath, "src/generated.props"), TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task ExistingMemberMovedToItsTargetByAnotherUpdateDoesNotHoldUpRefresh()
    {
        // updating Some.Dependency also moves Some.Other.Dependency to 4.0.0 without reporting it, so Some.Other.Dependency's
        // own update has nothing to do; it's at its target, so the refresh goes ahead instead of leaving the pull request
        // in place, and the replacement lists only the update that was reported
        var discoveryCalls = 0;
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency", "Some.Other.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                            new() { DependencyName = "Some.Other.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: new TestDiscoveryWorker(input =>
            {
                // the first discovery is before any update; the next one sees Some.Other.Dependency at 4.0.0
                var otherDependencyVersion = discoveryCalls++ == 0 ? "3.0.0" : "4.0.0";
                return TwoDependencyDiscovery(otherDependencyVersion).RunAsync(input.Item1, input.Item2);
            }),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    "Some.Other.Dependency" => "4.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var newVersion = input.Item5;
                if (dependencyName == "Some.Other.Dependency")
                {
                    return new UpdateOperationResult() { UpdateOperations = [] };
                }

                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");
                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/src/project.csproj"] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("3.0.0"),
                new ClosePullRequest() { DependencyNames = ["Some.Dependency", "Some.Other.Dependency"], Reason = "dependencies_changed" },
                new CreatePullRequest()
                {
                    Dependencies = [
                        UpdatedDependency("Some.Dependency", "1.0.0", "2.0.0"),
                    ],
                    UpdatedDependencyFiles = [UpdatedProjectFile],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                    DependencyGroup = "test_group",
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
        Assert.Equal(2, discoveryCalls);
    }

    [Fact]
    public async Task ReplacementClosesRefreshedPullRequestRecordedUnderAnotherDirectory()
    {
        // the refreshed pull request recorded its update under /src/client, which root-directory resolution replaced
        // with /src; neither lookup finds it, but the replacement still closes it rather than leaving both open
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group", Rules = new() { ["patterns"] = new[] { "Some.Dependency" } } }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src/client" },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                RootDirectoriesByOriginalDirectory = ImmutableDictionary<string, ImmutableArray<string>>.Empty.Add("/src/client", ["/src"]),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TwoDependencyDiscovery("3.0.0"),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: SuccessfulUpdater(),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("3.0.0"),
                new ClosePullRequest() { DependencyNames = ["Some.Dependency"], Reason = "dependencies_changed" },
                new CreatePullRequest()
                {
                    Dependencies = [
                        UpdatedDependency("Some.Dependency", "1.0.0", "2.0.0"),
                    ],
                    UpdatedDependencyFiles = [UpdatedProjectFile],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                    DependencyGroup = "test_group",
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Fact]
    public async Task ExistingMembersInLaterDirectoriesAreUpdatedBeforeJoiningMembers()
    {
        // Another.Dependency would be joining the pull request in /src1, and Some.Dependency, which is in it, is in
        // /src2; the directories share Directory.Packages.props and the two updates can't both apply. Some.Dependency is
        // updated first even though its directory comes later, so it's Another.Dependency that's left out.
        await TestAsync(
            job: TwoDirectoryRefreshJob(),
            files: [
                ("Directory.Packages.props", "initial versions"),
                ("src1/project.csproj", "initial contents"),
                ("src2/project.csproj", "initial contents"),
            ],
            discoveryWorker: TwoDirectoryDiscovery(("Another.Dependency", "3.0.0"), ("Some.Dependency", "1.0.0")),
            analyzeWorker: TwoDirectoryAnalyzer(),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var (repoRoot, workspacePath, dependencyName, _, newVersion, _) = input;
                var versionsPath = Path.Join(repoRoot, "Directory.Packages.props");
                if (await File.ReadAllTextAsync(versionsPath) != "initial versions")
                {
                    // the other dependency's update holds a shared dependency at a version this update can't use
                    await File.WriteAllTextAsync(versionsPath, "partially updated versions");
                    return new UpdateOperationResult() { UpdateOperations = [], Error = new UpdateNotPossible([dependencyName]) };
                }

                await File.WriteAllTextAsync(versionsPath, $"versions with {dependencyName} {newVersion}");
                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/Directory.Packages.props"] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                DirectoryDependencyList("/src1", "Another.Dependency", "3.0.0"),
                DirectoryDependencyList("/src2", "Some.Dependency", "1.0.0"),
                new UpdateNotPossible(["Another.Dependency"]),
                UpdatedSomeDependencyPullRequest with
                {
                    UpdatedDependencyFiles = [new() { Directory = "/", Name = "Directory.Packages.props", Content = "versions with Some.Dependency 2.0.0" }],
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task NewMemberFailingInALaterDirectoryIsDroppedFromEveryDirectory(bool failInLaterDirectory)
    {
        // Another.Dependency would be joining the pull request in both directories; when its update succeeds in /src1
        // but fails in /src2, its edits in both are undone, including those to the Directory.Packages.props they share
        using var repoContents = new TemporaryDirectory();
        await TestAsync(
            job: TwoDirectoryRefreshJob(),
            files: [
                ("Directory.Packages.props", "initial versions"),
                ("src1/project.csproj", "initial contents"),
                ("src2/project.csproj", "initial contents"),
            ],
            discoveryWorker: TwoDirectoryDiscovery(("Another.Dependency", "3.0.0"), ("Another.Dependency", "3.0.0"), ("Some.Dependency", "1.0.0")),
            analyzeWorker: TwoDirectoryAnalyzer(),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var (repoRoot, workspacePath, dependencyName, _, newVersion, _) = input;
                var versionsPath = Path.Join(repoRoot, "Directory.Packages.props");
                await File.AppendAllTextAsync(versionsPath, $", {dependencyName} in {workspacePath}");
                await File.AppendAllTextAsync(Path.Join(repoRoot, workspacePath), $", {dependencyName}");
                if (failInLaterDirectory && dependencyName == "Another.Dependency" && workspacePath == "/src2/project.csproj")
                {
                    return new UpdateOperationResult() { UpdateOperations = [], Error = new UpdateNotPossible([dependencyName]) };
                }

                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = [workspacePath] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: failInLaterDirectory
                ? [
                    UpdaterStarted,
                    DirectoryDependencyList("/src1", "Another.Dependency", "3.0.0"),
                    DirectoryDependencyList("/src2", ("Another.Dependency", "3.0.0"), ("Some.Dependency", "1.0.0")),
                    new UpdateNotPossible(["Another.Dependency"]),
                    UpdatedSomeDependencyPullRequest with
                    {
                        UpdatedDependencyFiles = [
                            new() { Directory = "/", Name = "Directory.Packages.props", Content = "initial versions, Some.Dependency in /src2/project.csproj" },
                            new() { Directory = "/src2", Name = "project.csproj", Content = "initial contents, Some.Dependency" },
                        ],
                    },
                    new MarkAsProcessed("TEST-COMMIT-SHA"),
                ]
                : [
                    UpdaterStarted,
                    DirectoryDependencyList("/src1", "Another.Dependency", "3.0.0"),
                    DirectoryDependencyList("/src2", ("Another.Dependency", "3.0.0"), ("Some.Dependency", "1.0.0")),
                    new ClosePullRequest() { DependencyNames = ["Some.Dependency"], Reason = "dependencies_changed" },
                    new CreatePullRequest()
                    {
                        Dependencies = [
                            UpdatedDependency("Some.Dependency", "1.0.0", "2.0.0", "/src2", "/src2/project.csproj"),
                            UpdatedDependency("Another.Dependency", "3.0.0", "4.0.0", "/src1", "/src1/project.csproj"),
                            UpdatedDependency("Another.Dependency", "3.0.0", "4.0.0", "/src2", "/src2/project.csproj"),
                        ],
                        UpdatedDependencyFiles = [
                            new() { Directory = "/", Name = "Directory.Packages.props", Content = "initial versions, Some.Dependency in /src2/project.csproj, Another.Dependency in /src1/project.csproj, Another.Dependency in /src2/project.csproj" },
                            new() { Directory = "/src1", Name = "project.csproj", Content = "initial contents, Another.Dependency" },
                            new() { Directory = "/src2", Name = "project.csproj", Content = "initial contents, Some.Dependency, Another.Dependency" },
                        ],
                        BaseCommitSha = "TEST-COMMIT-SHA",
                        CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                        PrTitle = EndToEndTests.TestPullRequestTitle,
                        PrBody = EndToEndTests.TestPullRequestBody,
                        DependencyGroup = "test_group",
                    },
                    new MarkAsProcessed("TEST-COMMIT-SHA"),
                ],
            repoContentsPath: repoContents.DirectoryPath
        );
        Assert.Equal(
            failInLaterDirectory ? "initial contents" : "initial contents, Another.Dependency",
            await File.ReadAllTextAsync(Path.Join(repoContents.DirectoryPath, "src1/project.csproj"), TestContext.Current.CancellationToken));
    }

    [Theory]
    [InlineData("../shared/project.csproj", false)] // the same project, already updated by the other pull request under /src1
    [InlineData("project.csproj", true)] // a project only /src2 has, which the other pull request doesn't cover
    public async Task NewMemberInASharedProjectIsCoveredByAnotherGroupsPullRequestUnderEitherRoot(string projectInSecondDirectory, bool expectNewMember)
    {
        // root-directory resolution replaced /shared with /src1 and /src2, whose solutions both include its project;
        // another group's pull request recorded its update of Another.Dependency under /src1 only
        var secondProjectPath = expectNewMember ? "/src2/project.csproj" : "/shared/project.csproj";
        var job = TwoDirectoryRefreshJob();
        job = job with
        {
            ExistingGroupPullRequests = [
                .. job.ExistingGroupPullRequests,
                new()
                {
                    DependencyGroupName = "other_group",
                    Dependencies = [
                        new() { DependencyName = "Another.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0"), Directory = "/src1" },
                    ]
                },
            ],
            RootDirectoriesByOriginalDirectory = ImmutableDictionary<string, ImmutableArray<string>>.Empty.Add("/shared", ["/src1", "/src2"]),
        };
        static WorkspaceDiscoveryResult Discovery(string directory, string projectPath, params Dependency[] dependencies) => new()
        {
            Path = directory,
            Projects = [
                new() { FilePath = projectPath, Dependencies = [.. dependencies], ImportedFiles = [], AdditionalFiles = [] },
            ],
        };
        var anotherDependency = new Dependency("Another.Dependency", "3.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]);
        var someDependency = new Dependency("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]);
        await TestAsync(
            job: job,
            files: [
                ("shared/project.csproj", "initial contents"),
                ("src1/readme.md", ""),
                ("src2/project.csproj", "initial contents"),
            ],
            discoveryWorker: TestDiscoveryWorker.FromResults(
                ("/src1", Discovery("/src1", "../shared/project.csproj", anotherDependency)),
                ("/src2", Discovery("/src2", projectInSecondDirectory, anotherDependency, someDependency))
            ),
            analyzeWorker: TwoDirectoryAnalyzer(),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var (repoRoot, workspacePath, dependencyName, _, newVersion, _) = input;
                await File.AppendAllTextAsync(Path.Join(repoRoot, workspacePath), $", {dependencyName}");
                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = [workspacePath] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                DependencyListForFile("/shared/project.csproj", ("Another.Dependency", "3.0.0")),
                DependencyListForFile(secondProjectPath, ("Another.Dependency", "3.0.0"), ("Some.Dependency", "1.0.0")),
                .. expectNewMember
                    ? new object[]
                    {
                        new ClosePullRequest() { DependencyNames = ["Some.Dependency"], Reason = "dependencies_changed" },
                        new CreatePullRequest()
                        {
                            Dependencies = [
                                UpdatedDependency("Some.Dependency", "1.0.0", "2.0.0", "/src2", secondProjectPath),
                                UpdatedDependency("Another.Dependency", "3.0.0", "4.0.0", "/src2", secondProjectPath),
                            ],
                            UpdatedDependencyFiles = [new() { Directory = "/src2", Name = "project.csproj", Content = "initial contents, Some.Dependency, Another.Dependency" }],
                            BaseCommitSha = "TEST-COMMIT-SHA",
                            CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                            PrTitle = EndToEndTests.TestPullRequestTitle,
                            PrBody = EndToEndTests.TestPullRequestBody,
                            DependencyGroup = "test_group",
                        },
                    }
                    : [
                        UpdatedSomeDependencyPullRequest with
                        {
                            UpdatedDependencyFiles = [new() { Directory = "/shared", Name = "project.csproj", Content = "initial contents, Some.Dependency" }],
                        },
                    ],
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    [Theory]
    [InlineData("Directory.Packages.props", false)] // /src2's project imports it, so its version changes there too
    [InlineData("src1/project.csproj", true)] // only changes /src1, which the other pull request doesn't cover
    public async Task NewMemberChangingAFileThatAnotherGroupsPullRequestCoversIsNotAdded(string updatedFile, bool expectNewMember)
    {
        // another group's pull request updates Another.Dependency under /src2 only, so it can join from /src1 unless
        // updating it there also changes it for /src2
        var job = TwoDirectoryRefreshJob();
        job = job with
        {
            ExistingGroupPullRequests = [
                .. job.ExistingGroupPullRequests,
                new()
                {
                    DependencyGroupName = "other_group",
                    Dependencies = [
                        new() { DependencyName = "Another.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0"), Directory = "/src2" },
                    ]
                },
            ],
        };
        using var repoContents = new TemporaryDirectory();
        await TestAsync(
            job: job,
            files: [
                ("Directory.Packages.props", "initial versions"),
                ("src1/project.csproj", "initial contents"),
                ("src2/project.csproj", "initial contents"),
            ],
            discoveryWorker: TwoDirectoryDiscovery(("Another.Dependency", "3.0.0"), ("Another.Dependency", "3.0.0"), ("Some.Dependency", "1.0.0")),
            analyzeWorker: TwoDirectoryAnalyzer(),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var (repoRoot, workspacePath, dependencyName, _, newVersion, _) = input;
                var fileToUpdate = dependencyName == "Another.Dependency" ? updatedFile : workspacePath.TrimStart('/');
                await File.AppendAllTextAsync(Path.Join(repoRoot, fileToUpdate), $", {dependencyName}");
                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = [$"/{fileToUpdate}"] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                DirectoryDependencyList("/src1", "Another.Dependency", "3.0.0"),
                DirectoryDependencyList("/src2", ("Another.Dependency", "3.0.0"), ("Some.Dependency", "1.0.0")),
                .. expectNewMember
                    ? new object[]
                    {
                        new ClosePullRequest() { DependencyNames = ["Some.Dependency"], Reason = "dependencies_changed" },
                        new CreatePullRequest()
                        {
                            Dependencies = [
                                UpdatedDependency("Some.Dependency", "1.0.0", "2.0.0", "/src2", "/src2/project.csproj"),
                                UpdatedDependency("Another.Dependency", "3.0.0", "4.0.0", "/src1", "/src1/project.csproj"),
                            ],
                            UpdatedDependencyFiles = [
                                new() { Directory = "/src1", Name = "project.csproj", Content = "initial contents, Another.Dependency" },
                                new() { Directory = "/src2", Name = "project.csproj", Content = "initial contents, Some.Dependency" },
                            ],
                            BaseCommitSha = "TEST-COMMIT-SHA",
                            CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                            PrTitle = EndToEndTests.TestPullRequestTitle,
                            PrBody = EndToEndTests.TestPullRequestBody,
                            DependencyGroup = "test_group",
                        },
                    }
                    : [
                        UpdatedSomeDependencyPullRequest with
                        {
                            UpdatedDependencyFiles = [new() { Directory = "/src2", Name = "project.csproj", Content = "initial contents, Some.Dependency" }],
                        },
                    ],
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ],
            repoContentsPath: repoContents.DirectoryPath
        );
        Assert.Equal(
            "initial versions",
            await File.ReadAllTextAsync(Path.Join(repoContents.DirectoryPath, "Directory.Packages.props"), TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task NewMemberChangingAReferencedProjectThatAnotherGroupsPullRequestCoversIsNotAdded()
    {
        // projects in /src1 and /src2 both reference /shared's; another group's pull request updates Another.Dependency
        // under /src2, and updating it for /src1's own project changes the shared one as well
        var job = TwoDirectoryRefreshJob();
        job = job with
        {
            ExistingGroupPullRequests = [
                .. job.ExistingGroupPullRequests,
                new()
                {
                    DependencyGroupName = "other_group",
                    Dependencies = [
                        new() { DependencyName = "Another.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0"), Directory = "/src2" },
                    ]
                },
            ],
        };
        static WorkspaceDiscoveryResult Discovery(string directory, string dependencyName, string dependencyVersion) => new()
        {
            Path = directory,
            Projects = [
                new()
                {
                    FilePath = "../shared/project.csproj",
                    Dependencies = [new("Another.Dependency", "3.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"])],
                    ImportedFiles = [],
                    AdditionalFiles = [],
                },
                new()
                {
                    FilePath = "project.csproj",
                    Dependencies = [new(dependencyName, dependencyVersion, DependencyType.PackageReference, TargetFrameworks: ["net9.0"])],
                    ReferencedProjectPaths = ["../shared/project.csproj"],
                    ImportedFiles = [],
                    AdditionalFiles = [],
                },
            ],
        };
        static UpdatedDependencyList DependencyList(string directory, string dependencyName, string dependencyVersion)
        {
            var sharedProject = DependencyListForFile("/shared/project.csproj", ("Another.Dependency", "3.0.0"));
            var project = DependencyListForFile($"{directory}/project.csproj", (dependencyName, dependencyVersion));
            return new()
            {
                Dependencies = [.. sharedProject.Dependencies, .. project.Dependencies],
                DependencyFiles = [.. sharedProject.DependencyFiles, .. project.DependencyFiles],
            };
        }

        using var repoContents = new TemporaryDirectory();
        await TestAsync(
            job: job,
            files: [
                ("shared/project.csproj", "initial contents"),
                ("src1/project.csproj", "initial contents"),
                ("src2/project.csproj", "initial contents"),
            ],
            discoveryWorker: TestDiscoveryWorker.FromResults(
                ("/src1", Discovery("/src1", "Another.Dependency", "3.0.0")),
                ("/src2", Discovery("/src2", "Some.Dependency", "1.0.0"))
            ),
            analyzeWorker: TwoDirectoryAnalyzer(),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var (repoRoot, workspacePath, dependencyName, _, newVersion, _) = input;
                string[] updatedFiles = dependencyName == "Another.Dependency" ? ["/shared/project.csproj", workspacePath] : [workspacePath];
                foreach (var updatedFile in updatedFiles)
                {
                    await File.AppendAllTextAsync(Path.Join(repoRoot, updatedFile), $", {dependencyName}");
                }

                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = [.. updatedFiles] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                DependencyList("/src1", "Another.Dependency", "3.0.0"),
                DependencyList("/src2", "Some.Dependency", "1.0.0"),
                UpdatedSomeDependencyPullRequest with
                {
                    UpdatedDependencyFiles = [new() { Directory = "/src2", Name = "project.csproj", Content = "initial contents, Some.Dependency" }],
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ],
            repoContentsPath: repoContents.DirectoryPath
        );
        Assert.Equal(
            "initial contents",
            await File.ReadAllTextAsync(Path.Join(repoContents.DirectoryPath, "shared/project.csproj"), TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task SecurityOnlyRefreshLeavesOutOtherVulnerableMembers()
    {
        // Some.Other.Dependency is vulnerable too and matches the group, but a security-only job refreshes just the
        // dependencies it was given, so the pull request is updated in place without it
        await TestAsync(
            job: new Job()
            {
                AllowedUpdates = [new() { UpdateType = UpdateType.Security }],
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group", AppliesTo = "security-updates" }],
                DependencyGroupToRefresh = "test_group",
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "test_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src" },
                        ]
                    },
                ],
                SecurityAdvisories = [
                    new() { DependencyName = "Some.Dependency", AffectedVersions = [Requirement.Parse("= 1.0.0")] },
                    new() { DependencyName = "Some.Other.Dependency", AffectedVersions = [Requirement.Parse("= 3.0.0")] },
                ],
                SecurityUpdatesOnly = true,
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TwoDependencyDiscovery("3.0.0"),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var updatedVersion = input.Item3.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    // offered, so only the security-only restriction keeps it out
                    "Some.Other.Dependency" => "4.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {input.Item3.Name}"),
                };
                return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
            }),
            updaterWorker: SuccessfulUpdater(),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                UpdaterStarted,
                TwoDependencyList("3.0.0"),
                UpdatedSomeDependencyPullRequest,
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }

    // refreshes the group's pull request, which has Some.Dependency 2.0.0 in /src2, in a job for /src1 and /src2
    private static Job TwoDirectoryRefreshJob() => new()
    {
        Dependencies = ["Some.Dependency"],
        DependencyGroups = [new() { Name = "test_group" }],
        DependencyGroupToRefresh = "test_group",
        ExistingGroupPullRequests = [
            new()
            {
                DependencyGroupName = "test_group",
                Dependencies = [
                    new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/src2" },
                ]
            },
        ],
        Source = CreateJobSource("/src1", "/src2"),
        UpdatingAPullRequest = true,
    };

    // discovery of project.csproj in /src1 and /src2, which both import the repository root's Directory.Packages.props
    private static TestDiscoveryWorker TwoDirectoryDiscovery((string Name, string Version) firstDirectoryDependency, params (string Name, string Version)[] secondDirectoryDependencies)
    {
        static WorkspaceDiscoveryResult Discovery(string directory, IEnumerable<(string Name, string Version)> dependencies) => new()
        {
            Path = directory,
            Projects = [
                new()
                {
                    FilePath = "project.csproj",
                    Dependencies = [.. dependencies.Select(d => new Dependency(d.Name, d.Version, DependencyType.PackageReference, TargetFrameworks: ["net9.0"]))],
                    ImportedFiles = ["../Directory.Packages.props"],
                    AdditionalFiles = [],
                }
            ],
        };
        return TestDiscoveryWorker.FromResults(
            ("/src1", Discovery("/src1", [firstDirectoryDependency])),
            ("/src2", Discovery("/src2", secondDirectoryDependencies)));
    }

    private static TestAnalyzeWorker TwoDirectoryAnalyzer() => new(input =>
    {
        var updatedVersion = input.Item3.Name switch
        {
            "Some.Dependency" => "2.0.0",
            "Another.Dependency" => "4.0.0",
            _ => throw new NotImplementedException($"Test didn't expect to update dependency {input.Item3.Name}"),
        };
        return Task.FromResult(new AnalysisResult() { CanUpdate = true, UpdatedVersion = updatedVersion, UpdatedDependencies = [] });
    });

    private static UpdatedDependencyList DirectoryDependencyList(string directory, string name, string version) =>
        DirectoryDependencyList(directory, (name, version));

    private static UpdatedDependencyList DirectoryDependencyList(string directory, params (string Name, string Version)[] dependencies)
    {
        var list = DependencyListForFile($"{directory}/project.csproj", dependencies);
        return list with { DependencyFiles = ["/Directory.Packages.props", .. list.DependencyFiles] };
    }

    private static UpdatedDependencyList DependencyListForFile(string projectPath, params (string Name, string Version)[] dependencies) => new()
    {
        Dependencies = [
            .. dependencies.Select(d => new ReportedDependency()
            {
                Name = d.Name,
                Version = d.Version,
                Requirements = [
                    new() { Requirement = d.Version, File = projectPath, Groups = ["dependencies"] },
                ],
            }),
        ],
        DependencyFiles = [projectPath],
    };

    // the group pull request refreshed in place with Some.Dependency 2.0.0
    private static UpdatePullRequest UpdatedSomeDependencyPullRequest => new()
    {
        DependencyNames = ["Some.Dependency"],
        DependencyGroup = "test_group",
        UpdatedDependencyFiles = [UpdatedProjectFile],
        BaseCommitSha = "TEST-COMMIT-SHA",
        CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
        PrTitle = EndToEndTests.TestPullRequestTitle,
        PrBody = EndToEndTests.TestPullRequestBody,
    };

    private static readonly IncrementMetric UpdaterStarted = new()
    {
        Metric = "updater.started",
        Tags = new()
        {
            ["operation"] = "update_version_group_pr",
        }
    };

    private static readonly DependencyFile UpdatedProjectFile = new()
    {
        Directory = "/src",
        Name = "project.csproj",
        Content = "updated contents",
    };

    // discovery of /src/project.csproj with Some.Dependency 1.0.0 and Some.Other.Dependency at the given version
    private static TestDiscoveryWorker TwoDependencyDiscovery(string otherDependencyVersion) => TestDiscoveryWorker.FromResults(
        ("/src", new WorkspaceDiscoveryResult()
        {
            Path = "/src",
            Projects = [
                new()
                {
                    FilePath = "project.csproj",
                    Dependencies = [
                        new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                        new("Some.Other.Dependency", otherDependencyVersion, DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                    ],
                    ImportedFiles = [],
                    AdditionalFiles = [],
                }
            ],
        })
    );

    private static UpdatedDependencyList TwoDependencyList(string otherDependencyVersion) => new()
    {
        Dependencies = [
            new()
            {
                Name = "Some.Dependency",
                Version = "1.0.0",
                Requirements = [
                    new() { Requirement = "1.0.0", File = "/src/project.csproj", Groups = ["dependencies"] },
                ],
            },
            new()
            {
                Name = "Some.Other.Dependency",
                Version = otherDependencyVersion,
                Requirements = [
                    new() { Requirement = otherDependencyVersion, File = "/src/project.csproj", Groups = ["dependencies"] },
                ],
            }
        ],
        DependencyFiles = ["/src/project.csproj"],
    };

    private static ReportedDependencyWithDirectory UpdatedDependency(string name, string previousVersion, string version, string directory = "/src", string file = "/src/project.csproj") => new()
    {
        Name = name,
        Directory = directory,
        Version = version,
        Requirements = [
            new() { Requirement = version, File = file, Groups = ["dependencies"], Source = new() { SourceUrl = null } },
        ],
        PreviousVersion = previousVersion,
        PreviousRequirements = [
            new() { Requirement = previousVersion, File = file, Groups = ["dependencies"] },
        ],
    };

    private static TestUpdaterWorker SuccessfulUpdater() => new(async input =>
    {
        var repoRoot = input.Item1;
        var workspacePath = input.Item2;
        var dependencyName = input.Item3;
        var newVersion = input.Item5;

        await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");

        return new UpdateOperationResult()
        {
            UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/src/project.csproj"] }],
        };
    });

    [Fact]
    public async Task GeneratesCreatePullRequest()
    {
        await TestAsync(
            job: new Job()
            {
                Dependencies = ["Some.Dependency"],
                DependencyGroups = [new() { Name = "test_group" }],
                DependencyGroupToRefresh = "test_group",
                ExistingPullRequests = [
                    new()
                    {
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0") },
                            new() { DependencyName = "Some.Other.Dependency", DependencyVersion = NuGetVersion.Parse("4.0.0") },
                        ]
                    },
                ],
                Source = CreateJobSource("/src"),
                UpdatingAPullRequest = true,
            },
            files: [
                ("src/project.csproj", "initial contents"),
            ],
            discoveryWorker: TestDiscoveryWorker.FromResults(
                ("/src", new WorkspaceDiscoveryResult()
                {
                    Path = "/src",
                    Projects = [
                        new()
                        {
                            FilePath = "project.csproj",
                            Dependencies = [
                                new("Some.Dependency", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net9.0"]),
                            ],
                            ImportedFiles = [],
                            AdditionalFiles = [],
                        }
                    ],
                })
            ),
            analyzeWorker: new TestAnalyzeWorker(input =>
            {
                var repoRoot = input.Item1;
                var discovery = input.Item2;
                var dependencyInfo = input.Item3;
                var updatedVersion = dependencyInfo.Name switch
                {
                    "Some.Dependency" => "2.0.0",
                    _ => throw new NotImplementedException($"Test didn't expect to update dependency {dependencyInfo.Name}"),
                };

                return Task.FromResult(new AnalysisResult()
                {
                    CanUpdate = true,
                    UpdatedVersion = updatedVersion,
                    UpdatedDependencies = [],
                });
            }),
            updaterWorker: new TestUpdaterWorker(async input =>
            {
                var repoRoot = input.Item1;
                var workspacePath = input.Item2;
                var dependencyName = input.Item3;
                var previousVersion = input.Item4;
                var newVersion = input.Item5;
                var isTopLevel = input.Item6;

                await File.WriteAllTextAsync(Path.Join(repoRoot, workspacePath), "updated contents");

                return new UpdateOperationResult()
                {
                    UpdateOperations = [new DirectUpdate() { DependencyName = dependencyName, NewVersion = NuGetVersion.Parse(newVersion), UpdatedFiles = ["/src/project.csproj"] }],
                };
            }),
            expectedUpdateHandler: RefreshGroupUpdatePullRequestHandler.Instance,
            expectedApiMessages: [
                new IncrementMetric()
                {
                    Metric = "updater.started",
                    Tags = new()
                    {
                        ["operation"] = "update_version_group_pr",
                    }
                },
                new UpdatedDependencyList()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "Some.Dependency",
                            Version = "1.0.0",
                            Requirements = [
                                new() { Requirement = "1.0.0", File = "/src/project.csproj", Groups = ["dependencies"] },
                            ],
                        }
                    ],
                    DependencyFiles = ["/src/project.csproj"],
                },
                // the new pull request replaces the one being refreshed
                new ClosePullRequest() { DependencyNames = ["Some.Dependency"], Reason = "dependencies_changed" },
                new CreatePullRequest()
                {
                    Dependencies = [
                        new()
                        {
                            Name = "Some.Dependency",
                            Directory = "/src",
                            Version = "2.0.0",
                            Requirements = [
                                new() { Requirement = "2.0.0", File = "/src/project.csproj", Groups = ["dependencies"], Source = new() { SourceUrl = null } },
                            ],
                            PreviousVersion = "1.0.0",
                            PreviousRequirements = [
                                new() { Requirement = "1.0.0", File = "/src/project.csproj", Groups = ["dependencies"] },
                            ],
                        }
                    ],
                    UpdatedDependencyFiles = [
                        new()
                        {
                            Directory = "/src",
                            Name = "project.csproj",
                            Content = "updated contents",
                        }
                    ],
                    BaseCommitSha = "TEST-COMMIT-SHA",
                    CommitMessage = EndToEndTests.TestPullRequestCommitMessage,
                    PrTitle = EndToEndTests.TestPullRequestTitle,
                    PrBody = EndToEndTests.TestPullRequestBody,
                    DependencyGroup = "test_group",
                },
                new MarkAsProcessed("TEST-COMMIT-SHA"),
            ]
        );
    }
}
