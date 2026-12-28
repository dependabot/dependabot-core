using System.Collections.Immutable;
using System.Text;
using System.Text.Json;

using NuGet;
using NuGet.Common;
using NuGet.Configuration;
using NuGet.Frameworks;
using NuGet.Packaging.Core;
using NuGet.Protocol;
using NuGet.Protocol.Core.Types;
using NuGet.Versioning;

using NuGetUpdater.Core.Analyze;
using NuGetUpdater.Core.Discover;
using NuGetUpdater.Core.Run.ApiModel;
using NuGetUpdater.Core.Test.Update;

using Xunit;

namespace NuGetUpdater.Core.Test.Analyze;

public partial class AnalyzeWorkerTests : AnalyzeWorkerTestBase
{
    [Fact]
    public async Task FindsPeerUpdatesUsingCustomAssetTargetFallback()
    {
        var result = await AnalyzeRestoredFrameworkFallbackProjectAsync(
            projectContent: """
                <Project Sdk="Microsoft.NET.Sdk">
                  <PropertyGroup>
                    <TargetFramework>net10.0-windows</TargetFramework>
                    <DisableImplicitAssetTargetFallback>true</DisableImplicitAssetTargetFallback>
                    <AssetTargetFallback>net35</AssetTargetFallback>
                  </PropertyGroup>
                  <ItemGroup>
                    <PackageReference Include="Some.Package" Version="1.0.0" />
                    <PackageReference Include="Other.Package" Version="1.0.0" />
                  </ItemGroup>
                </Project>
                """,
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net35", [("net35", [("Other.Package", "[1.0.0]")])]),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "2.0.0", "net35",
                    [("net35", [("Other.Package", "[2.0.0]")]), ("net46", [("Other.Package", "[3.0.0]")])]),
                MockNuGetPackage.CreateSimplePackage("Other.Package", "1.0.0", "net35"),
                MockNuGetPackage.CreateSimplePackage("Other.Package", "2.0.0", "net35"),
                MockNuGetPackage.CreateSimplePackage("Other.Package", "3.0.0", "net35"),
            ]);

        Assert.True(result.CanUpdate);
        Assert.Equal("2.0.0", result.UpdatedVersion);
        Assert.Equal("2.0.0", Assert.Single(result.UpdatedDependencies, dependency => dependency.Name == "Other.Package").Version);
    }

    [Fact]
    public async Task FindsUpdatedVersionUsingRestoredFrameworkFallbacks()
    {
        var result = await AnalyzeRestoredFrameworkFallbackProjectAsync(
            projectContent: """
                <Project Sdk="Microsoft.NET.Sdk">
                  <PropertyGroup>
                    <TargetFramework>net10.0-windows</TargetFramework>
                  </PropertyGroup>
                  <ItemGroup>
                    <PackageReference Include="Some.Package" Version="1.0.0" />
                  </ItemGroup>
                </Project>
                """,
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net35"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "2.0.0", "net35"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "3.0.0", "net11.0"),
            ]);

        Assert.True(result.CanUpdate);
        Assert.False(result.VersionComesFromMultiDependencyProperty);
        Assert.Equal("2.0.0", result.UpdatedVersion);
        Assert.Equal("2.0.0", Assert.Single(result.UpdatedDependencies).Version);
    }

    [Fact]
    public async Task DoesNotUpdateWhenRestoredFrameworkFallbacksAreDisabled()
    {
        var result = await AnalyzeRestoredFrameworkFallbackProjectAsync(
            projectContent: """
                <Project Sdk="Microsoft.NET.Sdk">
                  <PropertyGroup>
                    <TargetFramework>net10.0-windows</TargetFramework>
                    <DisableImplicitAssetTargetFallback>true</DisableImplicitAssetTargetFallback>
                  </PropertyGroup>
                  <ItemGroup>
                    <PackageReference Include="Some.Package" Version="1.0.0" />
                  </ItemGroup>
                </Project>
                """,
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net10.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "2.0.0", "net35"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "3.0.0", "net11.0"),
            ]);

        Assert.False(result.CanUpdate);
        Assert.False(result.VersionComesFromMultiDependencyProperty);
        Assert.Equal("1.0.0", result.UpdatedVersion);
        Assert.Empty(result.UpdatedDependencies);
    }

    [Fact]
    public async Task FindsUpdatedSharedVersionUsingFrameworkFallbacks()
    {
        var evaluation = new EvaluationResult(EvaluationResultType.Success, "$(SomePackageVersion)", "1.0.0", "SomePackageVersion", ErrorMessage: null);
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net35"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "2.0.0", "net35"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "3.0.0", "net11.0"),
                MockNuGetPackage.CreateSimplePackage("Other.Package", "1.0.0", "net35"),
                MockNuGetPackage.CreateSimplePackage("Other.Package", "2.0.0", "net35"),
            ],
            discovery: new()
            {
                Path = "/",
                Projects =
                [
                    new()
                    {
                        FilePath = "project.csproj",
                        TargetFrameworks = ["net10.0-windows"],
                        TargetFrameworkFallbacks = ImmutableDictionary<string, TargetFrameworkFallback>.Empty.Add("net10.0-windows", new(["net461"], AssetTargetFallback: true)),
                        Dependencies =
                        [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference, EvaluationResult: evaluation, TargetFrameworks: ["net10.0-windows"]),
                            new("Other.Package", "1.0.0", DependencyType.PackageReference, EvaluationResult: evaluation, TargetFrameworks: ["net10.0-windows"]),
                        ],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "2.0.0",
                CanUpdate = true,
                VersionComesFromMultiDependencyProperty = true,
                UpdatedDependencies =
                [
                    new("Some.Package", "2.0.0", DependencyType.PackageReference, TargetFrameworks: ["net10.0-windows"]),
                    new("Other.Package", "2.0.0", DependencyType.PackageReference, TargetFrameworks: ["net10.0-windows"]),
                ],
            });
    }

    [Fact]
    public async Task DoesNotUpdateSharedVersionWithoutFrameworkFallbacks()
    {
        var evaluation = new EvaluationResult(EvaluationResultType.Success, "$(SomePackageVersion)", "1.0.0", "SomePackageVersion", ErrorMessage: null);
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net10.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "2.0.0", "net35"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "3.0.0", "net11.0"),
                MockNuGetPackage.CreateSimplePackage("Other.Package", "1.0.0", "net10.0"),
                MockNuGetPackage.CreateSimplePackage("Other.Package", "2.0.0", "net35"),
            ],
            discovery: new()
            {
                Path = "/",
                Projects =
                [
                    new()
                    {
                        FilePath = "project.csproj",
                        TargetFrameworks = ["net10.0-windows"],
                        Dependencies =
                        [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference, EvaluationResult: evaluation, TargetFrameworks: ["net10.0-windows"]),
                            new("Other.Package", "1.0.0", DependencyType.PackageReference, EvaluationResult: evaluation, TargetFrameworks: ["net10.0-windows"]),
                        ],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.0.0",
                CanUpdate = false,
                VersionComesFromMultiDependencyProperty = true,
                UpdatedDependencies = [],
            });
    }

    [Fact]
    public async Task DoesNotShareFrameworkFallbacksBetweenProjects()
    {
        var project = new ProjectDiscoveryResult
        {
            FilePath = "project.csproj",
            TargetFrameworks = ["net10.0-windows"],
            TargetFrameworkFallbacks = ImmutableDictionary<string, TargetFrameworkFallback>.Empty.Add("net10.0-windows", new(["net461"], AssetTargetFallback: true)),
            Dependencies = [new("Some.Package", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net10.0-windows"])],
            ImportedFiles = [],
            AdditionalFiles = [],
        };
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net10.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "2.0.0", "net35"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "3.0.0", "net11.0"),
            ],
            discovery: new()
            {
                Path = "/",
                Projects =
                [
                    project,
                    project with
                    {
                        FilePath = "strict/strict.csproj",
                        TargetFrameworkFallbacks = ImmutableDictionary<string, TargetFrameworkFallback>.Empty,
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.0.0",
                CanUpdate = false,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [],
            });
    }

    [Fact]
    public async Task DoesNotShareFrameworkFallbacksWithTransitiveConsumersForSharedVersions()
    {
        var evaluation = new EvaluationResult(EvaluationResultType.Success, "$(SomePackageVersion)", "1.0.0", "SomePackageVersion", ErrorMessage: null);
        var project = new ProjectDiscoveryResult
        {
            FilePath = "project.csproj",
            TargetFrameworks = ["net10.0-windows"],
            TargetFrameworkFallbacks = ImmutableDictionary<string, TargetFrameworkFallback>.Empty.Add("net10.0-windows", new(["net461"], AssetTargetFallback: true)),
            Dependencies =
            [
                new("Some.Package", "1.0.0", DependencyType.PackageReference, EvaluationResult: evaluation, TargetFrameworks: ["net10.0-windows"]),
                new("Other.Package", "1.0.0", DependencyType.PackageReference, EvaluationResult: evaluation, TargetFrameworks: ["net10.0-windows"]),
            ],
            ImportedFiles = [],
            AdditionalFiles = [],
        };
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net10.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "2.0.0", "net35"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "3.0.0", "net11.0"),
                MockNuGetPackage.CreateSimplePackage("Other.Package", "1.0.0", "net35"),
                MockNuGetPackage.CreateSimplePackage("Other.Package", "2.0.0", "net35"),
            ],
            discovery: new()
            {
                Path = "/",
                Projects =
                [
                    project,
                    project with
                    {
                        FilePath = "strict/strict.csproj",
                        TargetFrameworkFallbacks = ImmutableDictionary<string, TargetFrameworkFallback>.Empty,
                        ReferencedProjectPaths = ["../project.csproj"],
                        Dependencies = [new("Some.Package", "1.0.0", DependencyType.Unknown, TargetFrameworks: ["net10.0-windows"], IsTopLevel: false)],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.0.0",
                CanUpdate = false,
                VersionComesFromMultiDependencyProperty = true,
                UpdatedDependencies = [],
            });
    }

    private static async Task<AnalysisResult> AnalyzeRestoredFrameworkFallbackProjectAsync(string projectContent, MockNuGetPackage[] packages)
    {
        using var directory = await TemporaryDirectory.CreateWithContentsAsync(("project.csproj", projectContent));
        await UpdateWorkerTestBase.MockNuGetPackagesInDirectory(packages, directory.DirectoryPath);
        var experiments = new ExperimentsManager();
        var logger = new TestLogger();
        var discoveryWorker = new DiscoveryWorker("TEST-JOB-ID", experiments, logger);
        var discovery = await discoveryWorker.RunWithErrorHandlingAsync(directory.DirectoryPath, "/");
        Assert.True(discovery.Error is null, JsonSerializer.Serialize(discovery.Error, AnalyzeWorker.SerializerOptions));
        Assert.True(Assert.Single(discovery.Projects).IsSuccess);

        var discoveryPath = Path.Combine(directory.DirectoryPath, "discovery.json");
        await File.WriteAllTextAsync(discoveryPath, JsonSerializer.Serialize(discovery, AnalyzeWorker.SerializerOptions), TestContext.Current.CancellationToken);
        var dependencyPath = Path.Combine(directory.DirectoryPath, "dependency.json");
        await File.WriteAllTextAsync(dependencyPath, JsonSerializer.Serialize(new DependencyInfo
        {
            Name = "Some.Package",
            Version = "1.0.0",
            IgnoredVersions = [],
            IsVulnerable = false,
            Vulnerabilities = [],
        }, AnalyzeWorker.SerializerOptions), TestContext.Current.CancellationToken);
        var analyzeWorker = new AnalyzeWorker("TEST-JOB-ID", experiments, logger);

        var result = await analyzeWorker.RunWithErrorHandlingAsync(directory.DirectoryPath, discoveryPath, dependencyPath);

        Assert.Null(result.Error);
        return result;
    }

    [Fact]
    public async Task FindsUpdatedVersion()
    {
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net8.0"), // initially this
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.1.0", "net8.0"), // should update to this
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.2.0", "net8.0"), // `IgnoredVersions` should prevent this from being selected
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [Requirement.Parse("> 1.1.0")],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.1.0",
                CanUpdate = true,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [
                    new("Some.Package", "1.1.0", DependencyType.PackageReference, TargetFrameworks: ["net8.0"]),
                ],
            }
        );
    }

    [Fact]
    public async Task FindsCompatibleVersionAfterSkippingNewerIncompatibleVersion()
    {
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "2.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "3.0.0", "net9.0"),
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "2.0.0",
                CanUpdate = true,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [
                    new("Some.Package", "2.0.0", DependencyType.PackageReference, TargetFrameworks: ["net8.0"]),
                ],
            }
        );
    }

    [Fact]
    public async Task FindsLowestCompatibleVersionForSecurityUpdate()
    {
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.1.0", "net9.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.2.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.3.0", "net8.0"),
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = true,
                Vulnerabilities = [
                    new()
                    {
                        DependencyName = "Some.Package",
                        PackageManager = "nuget",
                        VulnerableVersions = [Requirement.Parse("= 1.0.0")],
                        SafeVersions = [Requirement.Parse(">= 1.1.0")],
                    },
                ],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.2.0",
                CanUpdate = true,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [
                    new("Some.Package", "1.2.0", DependencyType.PackageReference, TargetFrameworks: ["net8.0"]),
                ],
            }
        );
    }

    [Fact]
    public async Task FindsUpdatedPeerDependencies()
    {
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "4.0.1", "net8.0", [(null, [("Some.Transitive.Dependency", "[4.0.1]")])]), // initially this
                MockNuGetPackage.CreateSimplePackage("Some.Package", "4.9.2", "net8.0", [(null, [("Some.Transitive.Dependency", "[4.9.2]")])]), // should update to this
                MockNuGetPackage.CreateSimplePackage("Some.Package", "4.9.3", "net8.0", [(null, [("Some.Transitive.Dependency", "[4.9.3]")])]), // will not update this far
                MockNuGetPackage.CreateSimplePackage("Some.Transitive.Dependency", "4.0.1", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Transitive.Dependency", "4.9.2", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Transitive.Dependency", "4.9.3", "net8.0"),
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Some.Package", "4.0.1", DependencyType.PackageReference),
                            new("Some.Transitive.Dependency", "4.0.1", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "4.0.1",
                IgnoredVersions = [Requirement.Parse("> 4.9.2")],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "4.9.2",
                CanUpdate = true,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [
                    new("Some.Package", "4.9.2", DependencyType.PackageReference, TargetFrameworks: ["net8.0"]),
                    new("Some.Transitive.Dependency", "4.9.2", DependencyType.Unknown, TargetFrameworks: ["net8.0"]),
                ],
            }
        );
    }

    [Fact]
    public async Task FindsLaterUpdatedVersionWhenEarlierVersionHasMissingTransitiveDependency()
    {
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.1.0", "net8.0", [(null, [("Missing.Transitive.Dependency", "1.0.0")])]),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.2.0", "net8.0"),
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = true,
                Vulnerabilities = [
                    new()
                    {
                        DependencyName = "Some.Package",
                        PackageManager = "nuget",
                        VulnerableVersions = [Requirement.Parse("= 1.0.0")],
                        SafeVersions = [Requirement.Parse(">= 1.1.0")],
                    },
                ],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.2.0",
                CanUpdate = true,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [
                    new("Some.Package", "1.2.0", DependencyType.PackageReference, TargetFrameworks: ["net8.0"]),
                ],
            }
        );
    }

    [Fact]
    public async Task ReturnsUpToDateWhenAllUpdatedVersionsHaveMissingTransitiveDependencies()
    {
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.1.0", "net8.0", [(null, [("Missing.Transitive.Dependency", "1.0.0")])]),
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = true,
                Vulnerabilities = [
                    new()
                    {
                        DependencyName = "Some.Package",
                        PackageManager = "nuget",
                        VulnerableVersions = [Requirement.Parse("= 1.0.0")],
                        SafeVersions = [Requirement.Parse(">= 1.1.0")],
                    },
                ],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.0.0",
                CanUpdate = false,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [],
            }
        );
    }

    [Fact]
    public async Task FailsToUpdateMultiPropertyVersion()
    {
        // Package.A and Package.B happen to share some versions but would fail to update in sync with each other.
        var evaluationResult = new EvaluationResult(EvaluationResultType.Success, "$(TestPackageVersion)", "4.5.0", "TestPackageVersion", ErrorMessage: null);
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Package.A", "4.5.0", "net8.0"), // initial package versions match, purely by accident
                MockNuGetPackage.CreateSimplePackage("Package.A", "4.9.2", "net8.0"), // subsequent versions do not match
                MockNuGetPackage.CreateSimplePackage("Package.A", "4.9.3", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Package.B", "4.5.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Package.B", "4.5.1", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Package.B", "4.5.2", "net8.0"),
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Package.A", "4.5.0", DependencyType.PackageReference, EvaluationResult: evaluationResult, TargetFrameworks: ["net8.0"]),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                    new()
                    {
                        FilePath = "./project2.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Package.B", "4.5.0", DependencyType.PackageReference, EvaluationResult: evaluationResult, TargetFrameworks: ["net8.0"]),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Package.A",
                Version = "4.5.0",
                IgnoredVersions = [Requirement.Parse("> 4.9.2")],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "4.5.0",
                CanUpdate = false,
                VersionComesFromMultiDependencyProperty = true,
                UpdatedDependencies = [],
            }
        );
    }


    [Fact]
    public async Task ReturnsUpToDate_ForMissingVersionProperty()
    {
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "4.0.1", "net8.0", [(null, [("Some.Transitive.Dependency", "[4.0.1]")])]), // initially this
                MockNuGetPackage.CreateSimplePackage("Some.Package", "4.9.2", "net8.0", [(null, [("Some.Transitive.Dependency", "[4.9.2]")])]), // should update to this
                MockNuGetPackage.CreateSimplePackage("Some.Package", "4.9.3", "net8.0", [(null, [("Some.Transitive.Dependency", "[4.9.3]")])]), // will not update this far
                MockNuGetPackage.CreateSimplePackage("Some.Transitive.Dependency", "4.0.1", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Transitive.Dependency", "4.9.2", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Transitive.Dependency", "4.9.3", "net8.0"),
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Some.Transitive.Dependency", "$(MissingPackageVersion)", DependencyType.PackageReference, EvaluationResult: new EvaluationResult(EvaluationResultType.PropertyNotFound, "$(MissingPackageVersion)", "$(MissingPackageVersion)", "$(MissingPackageVersion)", ErrorMessage: null)),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "$(MissingPackageVersion)",
                IgnoredVersions = [Requirement.Parse("> 4.9.2")],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "$(MissingPackageVersion)",
                CanUpdate = false,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [],
            }
        );
    }

    [Fact]
    public async Task ReturnsUpToDate_ForMissingDependency()
    {
        await TestAnalyzeAsync(
            packages:
            [
                // no packages listed
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference), // this was found in the source, but doesn't exist in any feed
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.0.0",
                CanUpdate = false,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [],
            }
        );
    }

    [Fact]
    public async Task ReturnsUpToDate_ForIgnoredRequirements()
    {
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "4.0.1", "net8.0", [(null, [("Some.Transitive.Dependency", "[4.0.1]")])]), // initially this
                MockNuGetPackage.CreateSimplePackage("Some.Package", "4.9.2", "net8.0", [(null, [("Some.Transitive.Dependency", "[4.9.2]")])]), // should update to this
                MockNuGetPackage.CreateSimplePackage("Some.Package", "4.9.3", "net8.0", [(null, [("Some.Transitive.Dependency", "[4.9.3]")])]), // will not update this far
                MockNuGetPackage.CreateSimplePackage("Some.Transitive.Dependency", "4.0.1", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Transitive.Dependency", "4.9.2", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Transitive.Dependency", "4.9.3", "net8.0"),
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Some.Transitive.Dependency", "4.0.1", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "4.0.1",
                IgnoredVersions = [Requirement.Parse("> 4.9.2")],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "4.0.1",
                CanUpdate = false,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [],
            }
        );
    }

    [Fact]
    public async Task DuplicateTargetFrameworksWithCasingDifferencesAreCombined()
    {
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.1.0", "net8.0"),
            ],
            discovery: new()
            {
                Path = "",
                Projects = [
                    new()
                    {
                        FilePath = "projecta/projecta.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net8.0"]),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                    new()
                    {
                        FilePath = "projectb/projectb.csproj",
                        TargetFrameworks = ["NET8.0"],
                        Dependencies = [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference, TargetFrameworks: ["net8.0"]),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    }
                ]
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IsVulnerable = false,
                IgnoredVersions = [],
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.1.0",
                CanUpdate = true,
                UpdatedDependencies = [
                    new("Some.Package", "1.1.0", DependencyType.PackageReference, TargetFrameworks: ["net8.0"]),
                ],
            }
        );
    }

    [Fact]
    public async Task IgnoredVersionsCanHandleWildcardSpecification()
    {
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net8.0"), // initially this
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.1.0", "net8.0"), // should update to this
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.2.0", "net8.0"), // `IgnoredVersions` should prevent this from being selected
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [Requirement.Parse("> 1.1.*")],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.1.0",
                CanUpdate = true,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [
                    new("Some.Package", "1.1.0", DependencyType.PackageReference, TargetFrameworks :["net8.0"]),
                ],
            }
        );
    }

    [Fact]
    public async Task IgnoredVersionsWithBareWildcardIgnoreTheWholePrefix()
    {
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "6.0.0", "net8.0"), // initially this
                MockNuGetPackage.CreateSimplePackage("Some.Package", "6.1.0", "net8.0"), // should update to this
                MockNuGetPackage.CreateSimplePackage("Some.Package", "7.0.0", "net8.0"), // `7.*` should ignore all 7.x versions
                MockNuGetPackage.CreateSimplePackage("Some.Package", "7.0.1", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "7.1.0", "net8.0"),
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Some.Package", "6.0.0", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "6.0.0",
                IgnoredVersions = [Requirement.Parse("7.*")],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "6.1.0",
                CanUpdate = true,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [
                    new("Some.Package", "6.1.0", DependencyType.PackageReference, TargetFrameworks: ["net8.0"]),
                ],
            }
        );
    }

    [Fact]
    public async Task SafeVersionsPropertyIsHonored()
    {
        await TestAnalyzeAsync(
            packages:
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net8.0"), // initially this
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.1.0", "net8.0"), // should update to this due to `SafeVersions`
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.2.0", "net8.0"), // this should not be considered
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = false,
                Vulnerabilities = [
                    new()
                    {
                        DependencyName = "Some.Package",
                        PackageManager = "nuget",
                        VulnerableVersions = [Requirement.Parse(">= 1.0.0, < 1.1.0")],
                        SafeVersions = [Requirement.Parse("= 1.1.0")]
                    }
                ],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.1.0",
                CanUpdate = true,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [
                    new("Some.Package", "1.1.0", DependencyType.PackageReference, TargetFrameworks :["net8.0"]),
                ],
            }
        );
    }

    [Fact]
    public async Task WindowsSpecificProjectAndWindowsSpecificDependency()
    {
        await TestAnalyzeAsync(
            packages: [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net6.0-windows7.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.1", "net6.0-windows7.0"),
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net9.0-windows"],
                        Dependencies = [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    },
                ],
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = false,
                Vulnerabilities = [
                    new()
                    {
                        DependencyName = "Some.Package",
                        PackageManager = "nuget",
                        VulnerableVersions = [],
                        SafeVersions = []
                    }
                ],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.0.1",
                CanUpdate = true,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [
                    new("Some.Package", "1.0.1", DependencyType.PackageReference, TargetFrameworks: ["net9.0-windows"]),
                ],
            }
        );
    }

    [Fact]
    public async Task VersionFinderCanHandle404FromPackageSource_V2()
    {
        static (int, byte[]) TestHttpHandler1(string uriString)
        {
            // this is a valid nuget package source, but doesn't contain anything
            var uri = new Uri(uriString, UriKind.Absolute);
            var baseUrl = $"{uri.Scheme}://{uri.Host}:{uri.Port}";
            return uri.PathAndQuery switch
            {
                "/api/v2/" => (200, Encoding.UTF8.GetBytes($"""
                    <service xmlns="http://www.w3.org/2007/app" xmlns:atom="http://www.w3.org/2005/Atom" xml:base="{baseUrl}/api/v2">
                        <workspace>
                            <atom:title type="text">Default</atom:title>
                            <collection href="Packages">
                                <atom:title type="text">Packages</atom:title>
                            </collection>
                        </workspace>
                    </service>
                    """)),
                _ => (404, Encoding.UTF8.GetBytes("{}")), // nothing else is found
            };
        }
        var aspNetCoreAppRefPackage = MockNuGetPackage.WellKnownReferencePackage("Microsoft.AspNetCore.App", "net8.0");
        var netCoreAppRefPackage = MockNuGetPackage.WellKnownReferencePackage("Microsoft.NETCore.App", "net8.0");
        var desktopAppRefPackage = MockNuGetPackage.WellKnownReferencePackage("Microsoft.WindowsDesktop.App", "net8.0");
        (int, byte[]) TestHttpHandler2(string uriString)
        {
            // this contains the actual package
            var uri = new Uri(uriString, UriKind.Absolute);
            var baseUrl = $"{uri.Scheme}://{uri.Host}:{uri.Port}";
            switch (uri.PathAndQuery)
            {
                case "/api/v2/":
                    return (200, Encoding.UTF8.GetBytes($"""
                        <service xmlns="http://www.w3.org/2007/app" xmlns:atom="http://www.w3.org/2005/Atom" xml:base="{baseUrl}/api/v2">
                            <workspace>
                                <atom:title type="text">Default</atom:title>
                                <collection href="Packages">
                                    <atom:title type="text">Packages</atom:title>
                                </collection>
                            </workspace>
                        </service>
                        """));
                case "/api/v2/FindPackagesById()?id='Some.Package'&semVerLevel=2.0.0":
                    return (200, Encoding.UTF8.GetBytes($"""
                        <feed xml:base="{baseUrl}/api/v2" xmlns="http://www.w3.org/2005/Atom"
                            xmlns:d="http://schemas.microsoft.com/ado/2007/08/dataservices"
                            xmlns:m="http://schemas.microsoft.com/ado/2007/08/dataservices/metadata"
                            xmlns:georss="http://www.georss.org/georss" xmlns:gml="http://www.opengis.net/gml">
                            <m:count>2</m:count>
                            <id>http://schemas.datacontract.org/2004/07/</id>
                            <title />
                            <updated>{DateTime.UtcNow:O}</updated>
                            <link rel="self" href="{baseUrl}/api/v2/Packages" />
                            <entry>
                                <id>{baseUrl}/api/v2/Packages(Id='Some.Package',Version='1.0.0')</id>
                                <content type="application/zip" src="{baseUrl}/api/v2/package/Some.Package/1.0.0" />
                                <m:properties>
                                    <d:Version>1.0.0</d:Version>
                                </m:properties>
                            </entry>
                            <entry>
                                <id>{baseUrl}/api/v2/Packages(Id='Some.Package',Version='1.2.3')</id>
                                <content type="application/zip" src="{baseUrl}/api/v2/package/Some.Package/1.2.3" />
                                <m:properties>
                                    <d:Version>1.2.3</d:Version>
                                </m:properties>
                            </entry>
                        </feed>
                        """));
                case "/api/v2/Packages(Id='Some.Package',Version='1.2.3')":
                    return (200, Encoding.UTF8.GetBytes($"""
                        <entry xml:base="{baseUrl}/api/v2" xmlns="http://www.w3.org/2005/Atom"
                            xmlns:d="http://schemas.microsoft.com/ado/2007/08/dataservices"
                            xmlns:m="http://schemas.microsoft.com/ado/2007/08/dataservices/metadata"
                            xmlns:georss="http://www.georss.org/georss" xmlns:gml="http://www.opengis.net/gml">
                            <id>{baseUrl}/api/v2/Packages(Id='Some.Package',Version='1.2.3')</id>
                            <updated>{DateTime.UtcNow:O}</updated>
                            <content type="application/zip" src="{baseUrl}/api/v2/package/Some.Package/1.2.3" />
                            <m:properties>
                                <d:Version>1.2.3</d:Version>
                            </m:properties>
                        </entry>
                        """));
                case "/api/v2/package/Some.Package/1.0.0":
                    return (200, MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net8.0").GetZipStream().ReadAllBytes());
                case "/api/v2/package/Some.Package/1.2.3":
                    return (200, MockNuGetPackage.CreateSimplePackage("Some.Package", "1.2.3", "net8.0").GetZipStream().ReadAllBytes());
                case "/api/v2/FindPackagesById()?id='Microsoft.AspNetCore.App.Ref'&semVerLevel=2.0.0":
                    return (200, Encoding.UTF8.GetBytes($"""
                        <feed xml:base="{baseUrl}/api/v2" xmlns="http://www.w3.org/2005/Atom"
                            xmlns:d="http://schemas.microsoft.com/ado/2007/08/dataservices"
                            xmlns:m="http://schemas.microsoft.com/ado/2007/08/dataservices/metadata"
                            xmlns:georss="http://www.georss.org/georss" xmlns:gml="http://www.opengis.net/gml">
                            <m:count>1</m:count>
                            <id>http://schemas.datacontract.org/2004/07/</id>
                            <title />
                            <updated>{DateTime.UtcNow:O}</updated>
                            <link rel="self" href="{baseUrl}/api/v2/Packages" />
                            <entry>
                                <id>{baseUrl}/api/v2/Packages(Id='Microsoft.AspNetCore.App.Ref',Version='{aspNetCoreAppRefPackage.Version}')</id>
                                <content type="application/zip" src="{baseUrl}/api/v2/package/Microsoft.AspNetCore.App.Ref/{aspNetCoreAppRefPackage.Version}" />
                                <m:properties>
                                    <d:Version>{aspNetCoreAppRefPackage.Version}</d:Version>
                                </m:properties>
                            </entry>
                        </feed>
                        """));
                case "/api/v2/FindPackagesById()?id='Microsoft.NETCore.App.Ref'&semVerLevel=2.0.0":
                    return (200, Encoding.UTF8.GetBytes($"""
                        <feed xml:base="{baseUrl}/api/v2" xmlns="http://www.w3.org/2005/Atom"
                            xmlns:d="http://schemas.microsoft.com/ado/2007/08/dataservices"
                            xmlns:m="http://schemas.microsoft.com/ado/2007/08/dataservices/metadata"
                            xmlns:georss="http://www.georss.org/georss" xmlns:gml="http://www.opengis.net/gml">
                            <m:count>1</m:count>
                            <id>http://schemas.datacontract.org/2004/07/</id>
                            <title />
                            <updated>{DateTime.UtcNow:O}</updated>
                            <link rel="self" href="{baseUrl}/api/v2/Packages" />
                            <entry>
                                <id>{baseUrl}/api/v2/Packages(Id='Microsoft.NETCore.App.Ref',Version='{netCoreAppRefPackage.Version}')</id>
                                <content type="application/zip" src="{baseUrl}/api/v2/package/Microsoft.NETCore.App.Ref/{netCoreAppRefPackage.Version}" />
                                <m:properties>
                                    <d:Version>{netCoreAppRefPackage.Version}</d:Version>
                                </m:properties>
                            </entry>
                        </feed>
                        """));
                case "/api/v2/FindPackagesById()?id='Microsoft.WindowsDesktop.App.Ref'&semVerLevel=2.0.0":
                    return (200, Encoding.UTF8.GetBytes($"""
                        <feed xml:base="{baseUrl}/api/v2" xmlns="http://www.w3.org/2005/Atom"
                            xmlns:d="http://schemas.microsoft.com/ado/2007/08/dataservices"
                            xmlns:m="http://schemas.microsoft.com/ado/2007/08/dataservices/metadata"
                            xmlns:georss="http://www.georss.org/georss" xmlns:gml="http://www.opengis.net/gml">
                            <m:count>1</m:count>
                            <id>http://schemas.datacontract.org/2004/07/</id>
                            <title />
                            <updated>{DateTime.UtcNow:O}</updated>
                            <link rel="self" href="{baseUrl}/api/v2/Packages" />
                            <entry>
                                <id>{baseUrl}/api/v2/Packages(Id='Microsoft.WindowsDesktop.App.Ref',Version='{desktopAppRefPackage.Version}')</id>
                                <content type="application/zip" src="{baseUrl}/api/v2/package/Microsoft.WindowsDesktop.App.Ref/{desktopAppRefPackage.Version}" />
                                <m:properties>
                                    <d:Version>{desktopAppRefPackage.Version}</d:Version>
                                </m:properties>
                            </entry>
                        </feed>
                        """));
                default:
                    if (uri.PathAndQuery == $"/api/v2/package/Microsoft.AspNetCore.App.Ref/{aspNetCoreAppRefPackage.Version}")
                    {
                        return (200, aspNetCoreAppRefPackage.GetZipStream().ReadAllBytes());
                    }
                    else if (uri.PathAndQuery == $"/api/v2/package/Microsoft.NETCore.App.Ref/{netCoreAppRefPackage.Version}")
                    {
                        return (200, netCoreAppRefPackage.GetZipStream().ReadAllBytes());
                    }
                    else if (uri.PathAndQuery == $"/api/v2/package/Microsoft.WindowsDesktop.App.Ref/{desktopAppRefPackage.Version}")
                    {
                        return (200, desktopAppRefPackage.GetZipStream().ReadAllBytes());
                    }

                    // nothing else is found
                    return (404, Encoding.UTF8.GetBytes("{}"));
            }
        }
        using var http1 = TestHttpServer.CreateTestServer(TestHttpHandler1);
        using var http2 = TestHttpServer.CreateTestServer(TestHttpHandler2);
        await TestAnalyzeAsync(
            extraFiles:
            [
                ("NuGet.Config", $"""
                    <configuration>
                      <packageSources>
                        <clear />
                        <add key="package_feed_1" value="{http1.BaseUrl.TrimEnd('/')}/api/v2/" allowInsecureConnections="true" />
                        <add key="package_feed_2" value="{http2.BaseUrl.TrimEnd('/')}/api/v2/" allowInsecureConnections="true" />
                      </packageSources>
                    </configuration>
                    """)
            ],
            discovery: new()
            {
                Path = "/",
                Projects =
                [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies =
                        [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    }
                ]
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.2.3",
                CanUpdate = true,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies =
                [
                    new("Some.Package", "1.2.3", DependencyType.PackageReference, TargetFrameworks :["net8.0"]),
                ],
            }
        );
    }

    [Fact]
    public async Task VersionFinderCanHandle404FromPackageSource_V3()
    {
        static (int, byte[]) TestHttpHandler1(string uriString)
        {
            // this is a valid nuget package source, but doesn't contain anything
            var uri = new Uri(uriString, UriKind.Absolute);
            var baseUrl = $"{uri.Scheme}://{uri.Host}:{uri.Port}";
            return uri.PathAndQuery switch
            {
                "/index.json" => (200, Encoding.UTF8.GetBytes($$"""
                    {
                        "version": "3.0.0",
                        "resources": [
                            {
                                "@id": "{{baseUrl}}/download",
                                "@type": "PackageBaseAddress/3.0.0"
                            },
                            {
                                "@id": "{{baseUrl}}/query",
                                "@type": "SearchQueryService"
                            },
                            {
                                "@id": "{{baseUrl}}/registrations",
                                "@type": "RegistrationsBaseUrl"
                            }
                        ]
                    }
                    """)),
                _ => (404, Encoding.UTF8.GetBytes("{}")), // nothing else is found
            };
        }
        var aspNetCoreAppRefPackage = MockNuGetPackage.WellKnownReferencePackage("Microsoft.AspNetCore.App", "net8.0");
        var netCoreAppRefPackage = MockNuGetPackage.WellKnownReferencePackage("Microsoft.NETCore.App", "net8.0");
        var desktopAppRefPackage = MockNuGetPackage.WellKnownReferencePackage("Microsoft.WindowsDesktop.App", "net8.0");
        (int, byte[]) TestHttpHandler2(string uriString)
        {
            // this contains the actual package
            var uri = new Uri(uriString, UriKind.Absolute);
            var baseUrl = $"{uri.Scheme}://{uri.Host}:{uri.Port}";
            switch (uri.PathAndQuery)
            {
                case "/index.json":
                    return (200, Encoding.UTF8.GetBytes($$"""
                        {
                            "version": "3.0.0",
                            "resources": [
                                {
                                    "@id": "{{baseUrl}}/download",
                                    "@type": "PackageBaseAddress/3.0.0"
                                },
                                {
                                    "@id": "{{baseUrl}}/query",
                                    "@type": "SearchQueryService"
                                },
                                {
                                    "@id": "{{baseUrl}}/registrations",
                                    "@type": "RegistrationsBaseUrl"
                                }
                            ]
                        }
                        """));
                case "/registrations/some.package/index.json":
                    return (200, Encoding.UTF8.GetBytes("""
                        {
                            "count": 1,
                            "items": [
                                {
                                    "lower": "1.0.0",
                                    "upper": "1.2.3",
                                    "items": [
                                        {
                                            "catalogEntry": {
                                                "listed": true,
                                                "version": "1.0.0"
                                            }
                                        },
                                        {
                                            "catalogEntry": {
                                                "listed": true,
                                                "version": "1.2.3"
                                            }
                                        }
                                    ]
                                }
                            ]
                        }
                        """));
                case "/download/some.package/index.json":
                    return (200, Encoding.UTF8.GetBytes("""
                        {
                            "versions": [
                                "1.0.0",
                                "1.2.3"
                            ]
                        }
                        """));
                case "/download/microsoft.aspnetcore.app.ref/index.json":
                    return (200, Encoding.UTF8.GetBytes($$"""
                        {
                            "versions": [
                                "{{aspNetCoreAppRefPackage.Version}}"
                            ]
                        }
                        """));
                case "/download/microsoft.netcore.app.ref/index.json":
                    return (200, Encoding.UTF8.GetBytes($$"""
                        {
                            "versions": [
                                "{{netCoreAppRefPackage.Version}}"
                            ]
                        }
                        """));
                case "/download/microsoft.windowsdesktop.app.ref/index.json":
                    return (200, Encoding.UTF8.GetBytes($$"""
                        {
                            "versions": [
                                "{{desktopAppRefPackage.Version}}"
                            ]
                        }
                        """));
                case "/download/some.package/1.0.0/some.package.1.0.0.nupkg":
                    return (200, MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net8.0").GetZipStream().ReadAllBytes());
                case "/download/some.package/1.2.3/some.package.1.2.3.nupkg":
                    return (200, MockNuGetPackage.CreateSimplePackage("Some.Package", "1.2.3", "net8.0").GetZipStream().ReadAllBytes());
                default:
                    if (uri.PathAndQuery == $"/download/microsoft.aspnetcore.app.ref/{aspNetCoreAppRefPackage.Version}/microsoft.aspnetcore.app.ref.{aspNetCoreAppRefPackage.Version}.nupkg")
                    {
                        return (200, aspNetCoreAppRefPackage.GetZipStream().ReadAllBytes());
                    }
                    else if (uri.PathAndQuery == $"/download/microsoft.netcore.app.ref/{netCoreAppRefPackage.Version}/microsoft.netcore.app.ref.{netCoreAppRefPackage.Version}.nupkg")
                    {
                        return (200, netCoreAppRefPackage.GetZipStream().ReadAllBytes());
                    }
                    else if (uri.PathAndQuery == $"/download/microsoft.windowsdesktop.app.ref/{desktopAppRefPackage.Version}/microsoft.windowsdesktop.app.ref.{desktopAppRefPackage.Version}.nupkg")
                    {
                        return (200, desktopAppRefPackage.GetZipStream().ReadAllBytes());
                    }

                    // nothing else is found
                    return (404, Encoding.UTF8.GetBytes("{}"));
            }
        }
        using var http1 = TestHttpServer.CreateTestServer(TestHttpHandler1);
        using var http2 = TestHttpServer.CreateTestServer(TestHttpHandler2);
        await TestAnalyzeAsync(
            extraFiles:
            [
                ("NuGet.Config", $"""
                    <configuration>
                      <packageSources>
                        <clear />
                        <add key="package_feed_1" value="{http1.BaseUrl.TrimEnd('/')}/index.json" allowInsecureConnections="true" />
                        <add key="package_feed_2" value="{http2.BaseUrl.TrimEnd('/')}/index.json" allowInsecureConnections="true" />
                      </packageSources>
                    </configuration>
                    """)
            ],
            discovery: new()
            {
                Path = "/",
                Projects =
                [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies =
                        [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    }
                ]
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.2.3",
                CanUpdate = true,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies =
                [
                    new("Some.Package", "1.2.3", DependencyType.PackageReference, TargetFrameworks :["net8.0"]),
                ],
            }
        );
    }

    [Fact]
    public async Task AnalysisCanContineWhenRegistrationJSONIsMalformed()
    {
        // from a case seen in the wild; a transitive dependency's registration JSON has an invalid `range` property
        // analysis should continue
        var aspNetCoreAppRefPackage = MockNuGetPackage.WellKnownReferencePackage("Microsoft.AspNetCore.App", "net8.0");
        var desktopAppRefPackage = MockNuGetPackage.WellKnownReferencePackage("Microsoft.WindowsDesktop.App", "net8.0");
        var netCoreAppRefPackage = MockNuGetPackage.WellKnownReferencePackage("Microsoft.NETCore.App", "net8.0",
            [
                ("data/FrameworkList.xml", Encoding.UTF8.GetBytes("""
                    <FileList TargetFrameworkIdentifier=".NETCoreApp" TargetFrameworkVersion="8.0" FrameworkName="Microsoft.NETCore.App" Name=".NET Runtime">
                    </FileList>
                    """))
            ]);
        (int, byte[]) TestHttpHandler(string uriString)
        {
            var uri = new Uri(uriString, UriKind.Absolute);
            var baseUrl = $"{uri.Scheme}://{uri.Host}:{uri.Port}";
            switch (uri.PathAndQuery)
            {
                // initial request is good
                case "/index.json":
                    return (200, Encoding.UTF8.GetBytes($$"""
                        {
                            "version": "3.0.0",
                            "resources": [
                                {
                                    "@id": "{{baseUrl}}/download",
                                    "@type": "PackageBaseAddress/3.0.0"
                                },
                                {
                                    "@id": "{{baseUrl}}/query",
                                    "@type": "SearchQueryService"
                                },
                                {
                                    "@id": "{{baseUrl}}/registrations",
                                    "@type": "RegistrationsBaseUrl"
                                }
                            ]
                        }
                        """));
                case "/registrations/some.package/index.json":
                    return (200, Encoding.UTF8.GetBytes("""
                        {
                            "count": 1,
                            "items": [
                                {
                                    "lower": "1.0.0",
                                    "upper": "1.1.0",
                                    "items": [
                                        {
                                            "catalogEntry": {
                                                "listed": true,
                                                "version": "1.0.0"
                                            }
                                        },
                                        {
                                            "catalogEntry": {
                                                "listed": true,
                                                "version": "1.1.0",
                                                "dependencyGroups": [
                                                    {
                                                        "dependencies": [
                                                            {
                                                                "id": "Some.Transitive.Dependency",
                                                                "range": "",
                                                                "comment": "The above range is invalid and fails the JSON parse"
                                                            }
                                                        ]
                                                    }
                                                ]
                                            }
                                        }
                                    ]
                                }
                            ]
                        }
                        """));
                case "/download/some.package/index.json":
                    return (200, Encoding.UTF8.GetBytes("""
                        {
                            "versions": [
                                "1.0.0",
                                "1.1.0"
                            ]
                        }
                        """));
                case "/download/some.package/1.0.0/some.package.1.0.0.nupkg":
                    return (200, MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net8.0").GetZipStream().ReadAllBytes());
                case "/download/some.package/1.1.0/some.package.1.1.0.nupkg":
                    return (200, MockNuGetPackage.CreateSimplePackage("Some.Package", "1.1.0", "net8.0").GetZipStream().ReadAllBytes());
                case "/download/microsoft.aspnetcore.app.ref/index.json":
                    return (200, Encoding.UTF8.GetBytes($$"""
                        {
                            "versions": [
                                "{{aspNetCoreAppRefPackage.Version}}"
                            ]
                        }
                        """));
                case "/download/microsoft.netcore.app.ref/index.json":
                    return (200, Encoding.UTF8.GetBytes($$"""
                        {
                            "versions": [
                                "{{netCoreAppRefPackage.Version}}"
                            ]
                        }
                        """));
                case "/download/microsoft.windowsdesktop.app.ref/index.json":
                    return (200, Encoding.UTF8.GetBytes($$"""
                        {
                            "versions": [
                                "{{desktopAppRefPackage.Version}}"
                            ]
                        }
                        """));
                default:
                    if (uri.PathAndQuery == $"/download/microsoft.aspnetcore.app.ref/{aspNetCoreAppRefPackage.Version}/microsoft.aspnetcore.app.ref.{aspNetCoreAppRefPackage.Version}.nupkg")
                    {
                        return (200, aspNetCoreAppRefPackage.GetZipStream().ReadAllBytes());
                    }

                    if (uri.PathAndQuery == $"/download/microsoft.netcore.app.ref/{netCoreAppRefPackage.Version}/microsoft.netcore.app.ref.{netCoreAppRefPackage.Version}.nupkg")
                    {
                        return (200, netCoreAppRefPackage.GetZipStream().ReadAllBytes());
                    }

                    if (uri.PathAndQuery == $"/download/microsoft.windowsdesktop.app.ref/{desktopAppRefPackage.Version}/microsoft.windowsdesktop.app.ref.{desktopAppRefPackage.Version}.nupkg")
                    {
                        return (200, desktopAppRefPackage.GetZipStream().ReadAllBytes());
                    }

                    // nothing else is found
                    return (404, Encoding.UTF8.GetBytes("{}"));
            }
        }
        using var http = TestHttpServer.CreateTestServer(TestHttpHandler);
        await TestAnalyzeAsync(
            extraFiles:
            [
                ("NuGet.Config", $"""
                    <configuration>
                      <packageSources>
                        <clear />
                        <add key="package_feed" value="{http.BaseUrl.TrimEnd('/')}/index.json" allowInsecureConnections="true" />
                      </packageSources>
                    </configuration>
                    """)
            ],
            discovery: new()
            {
                Path = "/",
                Projects =
                [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies =
                        [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    }
                ]
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                CanUpdate = true,
                UpdatedVersion = "1.1.0",
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies =
                [
                    new("Some.Package", "1.1.0", DependencyType.PackageReference, TargetFrameworks: ["net8.0"]),
                ],
            }
        );
    }

    [Fact]
    public async Task ResultFileHasCorrectShapeForAuthenticationFailure()
    {
        using var temporaryDirectory = await TemporaryDirectory.CreateWithContentsAsync([]);
        await AnalyzeWorker.WriteResultsAsync(temporaryDirectory.DirectoryPath, "Some.Dependency", new()
        {
            Error = new PrivateSourceAuthenticationFailure(["<some package feed>"]),
            UpdatedVersion = "",
            UpdatedDependencies = [],
        }, new TestLogger());
        var discoveryContents = await File.ReadAllTextAsync(Path.Combine(temporaryDirectory.DirectoryPath, "Some.Dependency.json"), TestContext.Current.CancellationToken);

        // raw result file should look like this:
        // {
        //   ...
        //   "Error": {
        //     "error-type": "private_source_authentication_failure",
        //     "error-details": {
        //       "source": "(<some package feed>)"
        //     }
        //   }
        //   "ErrorDetails": "<some package feed>",
        //   ...
        // }
        var jsonDocument = JsonDocument.Parse(discoveryContents);
        var error = jsonDocument.RootElement.GetProperty("Error");
        var errorType = error.GetProperty("error-type");
        var errorDetails = error.GetProperty("error-details");
        var errorSource = errorDetails.GetProperty("source");

        Assert.Equal("private_source_authentication_failure", errorType.GetString());
        Assert.Equal("(<some package feed>)", errorSource.GetString());
    }

    [Fact]
    public async Task ReportsPrivateSourceAuthenticationFailure()
    {
        static (int, string) TestHttpHandler(string uriString)
        {
            var uri = new Uri(uriString, UriKind.Absolute);
            var baseUrl = $"{uri.Scheme}://{uri.Host}:{uri.Port}";
            return uri.PathAndQuery switch
            {
                // initial request is good
                "/index.json" => (200, $$"""
                    {
                        "version": "3.0.0",
                        "resources": [
                            {
                                "@id": "{{baseUrl}}/download",
                                "@type": "PackageBaseAddress/3.0.0"
                            },
                            {
                                "@id": "{{baseUrl}}/query",
                                "@type": "SearchQueryService"
                            },
                            {
                                "@id": "{{baseUrl}}/registrations",
                                "@type": "RegistrationsBaseUrl"
                            }
                        ]
                    }
                    """),
                // all other requests are unauthorized
                _ => (401, "{}"),
            };
        }
        using var http = TestHttpServer.CreateTestStringServer(TestHttpHandler);
        await TestAnalyzeAsync(
            extraFiles:
            [
                ("NuGet.Config", $"""
                    <configuration>
                      <packageSources>
                        <clear />
                        <add key="private_feed" value="{http.BaseUrl.TrimEnd('/')}/index.json" allowInsecureConnections="true" />
                      </packageSources>
                    </configuration>
                    """)
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net8.0"],
                        Dependencies = [
                            new("Some.Package", "1.2.3", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    }
                ]
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.2.3",
                IgnoredVersions = [],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                Error = new PrivateSourceAuthenticationFailure([$"{http.BaseUrl.TrimEnd('/')}/index.json"]),
                UpdatedVersion = string.Empty,
                CanUpdate = false,
                UpdatedDependencies = [],
            }
        );
    }

    [Fact]
    public async Task AnalysisFailsWhenNewerPackageDownloadIsDenied()
    {
        static (int, byte[]) TestHttpHandler(string uriString)
        {
            var uri = new Uri(uriString, UriKind.Absolute);
            var baseUrl = $"{uri.Scheme}://{uri.Host}:{uri.Port}";
            return uri.PathAndQuery switch
            {
                // initial request is good
                "/index.json" => (200, Encoding.UTF8.GetBytes($$"""
                    {
                        "version": "3.0.0",
                        "resources": [
                            {
                                "@id": "{{baseUrl}}/download",
                                "@type": "PackageBaseAddress/3.0.0"
                            },
                            {
                                "@id": "{{baseUrl}}/query",
                                "@type": "SearchQueryService"
                            },
                            {
                                "@id": "{{baseUrl}}/registrations",
                                "@type": "RegistrationsBaseUrl"
                            }
                        ]
                    }
                    """)),
                // request for package index is good
                "/registrations/some.package/index.json" => (200, Encoding.UTF8.GetBytes("""
                        {
                            "count": 1,
                            "items": [
                                {
                                    "lower": "1.0.0",
                                    "upper": "1.1.0",
                                    "items": [
                                        {
                                            "catalogEntry": {
                                                "listed": true,
                                                "version": "1.0.0"
                                            }
                                        },
                                        {
                                            "catalogEntry": {
                                                "listed": true,
                                                "version": "1.1.0"
                                            }
                                        }
                                    ]
                                }
                            ]
                        }
                        """)),
                // request for versions is good
                "/download/some.package/index.json" => (200, Encoding.UTF8.GetBytes("""
                    {
                        "versions": [
                            "1.0.0",
                            "1.1.0"
                        ]
                    }
                    """)),
                // download of old package is good
                "/download/some.package/1.0.0/some.package.1.0.0.nupkg" => (200, MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net9.0").GetZipStream().ReadAllBytes()),
                // download of new package is denied
                "/download/some.package/1.1.0/some.package.1.1.0.nupkg" => (401, Array.Empty<byte>()),
                // all other requests are not found
                _ => (404, Encoding.UTF8.GetBytes("{}")),
            };
        }
        using var http = TestHttpServer.CreateTestServer(TestHttpHandler);
        await TestAnalyzeAsync(
            extraFiles:
            [
                ("NuGet.Config", $"""
                    <configuration>
                      <packageSources>
                        <clear />
                        <add key="private_feed" value="{http.BaseUrl.TrimEnd('/')}/index.json" allowInsecureConnections="true" />
                      </packageSources>
                    </configuration>
                    """)
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net9.0"],
                        Dependencies = [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    }
                ]
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                UpdatedVersion = "1.0.0",
                CanUpdate = false,
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [],
            }
        );
    }

    [Fact]
    public async Task CandidatePackageIsDownloadedOnceDuringVersionSelection()
    {
        var packageDownloadCount = 0;
        var packageId = "Some.Package.SingleCompatibilityCheck";
        var packageIdLower = packageId.ToLowerInvariant();
        var packageBytes = MockNuGetPackage.CreateSimplePackage(packageId, "1.1.0", "net8.0").GetZipStream().ReadAllBytes();

        (int, byte[]) TestHttpHandler(string uriString)
        {
            var uri = new Uri(uriString, UriKind.Absolute);
            var baseUrl = $"{uri.Scheme}://{uri.Host}:{uri.Port}";
            if (uri.AbsolutePath == $"/download/{packageIdLower}/1.1.0/{packageIdLower}.1.1.0.nupkg")
            {
                Interlocked.Increment(ref packageDownloadCount);
                return (200, packageBytes);
            }

            return uri.PathAndQuery switch
            {
                "/index.json" => (200, Encoding.UTF8.GetBytes($$"""
                    {
                        "version": "3.0.0",
                        "resources": [
                            {
                                "@id": "{{baseUrl}}/download",
                                "@type": "PackageBaseAddress/3.0.0"
                            },
                            {
                                "@id": "{{baseUrl}}/registrations",
                                "@type": "RegistrationsBaseUrl"
                            }
                        ]
                    }
                    """)),
                var path when path == $"/registrations/{packageIdLower}/index.json" => (200, Encoding.UTF8.GetBytes("""
                    {
                        "count": 1,
                        "items": [
                            {
                                "lower": "1.0.0",
                                "upper": "1.1.0",
                                "items": [
                                    {
                                        "catalogEntry": {
                                            "listed": true,
                                            "version": "1.0.0"
                                        }
                                    },
                                    {
                                        "catalogEntry": {
                                            "listed": true,
                                            "version": "1.1.0"
                                        }
                                    }
                                ]
                            }
                        ]
                    }
                    """)),
                var path when path == $"/download/{packageIdLower}/index.json" => (200, Encoding.UTF8.GetBytes("""
                    {
                        "versions": [
                            "1.0.0",
                            "1.1.0"
                        ]
                    }
                    """)),
                _ => (404, Encoding.UTF8.GetBytes("{}")),
            };
        }

        using var http = TestHttpServer.CreateTestServer(TestHttpHandler);
        using var tempDir = await TemporaryDirectory.CreateWithContentsAsync(
            ("NuGet.Config", $"""
                <configuration>
                  <packageSources>
                    <clear />
                    <add key="private_feed" value="{http.BaseUrl.TrimEnd('/')}/index.json" allowInsecureConnections="true" />
                  </packageSources>
                </configuration>
                """)
        );
        var dependencyInfo = new DependencyInfo()
        {
            Name = packageId,
            Version = "1.0.0",
            IsVulnerable = false,
            IgnoredVersions = [],
            Vulnerabilities = [],
        };
        var logger = new TestLogger();
        var nugetContext = new NuGetContext(tempDir.DirectoryPath);

        var versionResult = await VersionFinder.GetCandidateVersionsAsync(
            dependencyInfo,
            DateTimeOffset.UtcNow,
            nugetContext,
            logger,
            CancellationToken.None);
        Assert.Equal(0, packageDownloadCount);

        var selectedVersion = await AnalyzeWorker.FindUpdatedVersionAsync(
            ImmutableHashSet.Create(packageId),
            dependencyInfo,
            versionResult,
            [NuGetFramework.Parse("net8.0")],
            findLowestVersion: false,
            DateTimeOffset.UtcNow,
            nugetContext,
            logger,
            candidateValidator: null,
            CancellationToken.None);

        Assert.Equal(NuGetVersion.Parse("1.1.0"), selectedVersion);
        Assert.Equal(1, packageDownloadCount);
    }

    [Fact]
    public async Task CandidatePackageInJobCacheIsReusedAfterSourceDiscovery()
    {
        var packageDownloadCount = 0;
        var packageId = "Some.Package.CachedCompatibilityCheck";
        var packageIdLower = packageId.ToLowerInvariant();

        (int, byte[]) TestHttpHandler(string uriString)
        {
            var uri = new Uri(uriString, UriKind.Absolute);
            var baseUrl = $"{uri.Scheme}://{uri.Host}:{uri.Port}";
            if (uri.AbsolutePath.EndsWith(".nupkg", StringComparison.Ordinal))
            {
                Interlocked.Increment(ref packageDownloadCount);
                return (404, Array.Empty<byte>());
            }

            return uri.PathAndQuery switch
            {
                "/index.json" => (200, Encoding.UTF8.GetBytes($$"""
                    {
                        "version": "3.0.0",
                        "resources": [
                            {
                                "@id": "{{baseUrl}}/download",
                                "@type": "PackageBaseAddress/3.0.0"
                            },
                            {
                                "@id": "{{baseUrl}}/registrations",
                                "@type": "RegistrationsBaseUrl"
                            }
                        ]
                    }
                    """)),
                var path when path == $"/registrations/{packageIdLower}/index.json" => (200, Encoding.UTF8.GetBytes("""
                    {
                        "count": 1,
                        "items": [
                            {
                                "lower": "1.0.0",
                                "upper": "1.1.0",
                                "items": [
                                    {
                                        "catalogEntry": {
                                            "listed": true,
                                            "version": "1.0.0"
                                        }
                                    },
                                    {
                                        "catalogEntry": {
                                            "listed": true,
                                            "version": "1.1.0"
                                        }
                                    }
                                ]
                            }
                        ]
                    }
                    """)),
                var path when path == $"/download/{packageIdLower}/index.json" => (200, Encoding.UTF8.GetBytes("""
                    {
                        "versions": [
                            "1.0.0",
                            "1.1.0"
                        ]
                    }
                    """)),
                _ => (404, Encoding.UTF8.GetBytes("{}")),
            };
        }

        using var http = TestHttpServer.CreateTestServer(TestHttpHandler);
        using var tempDir = await TemporaryDirectory.CreateWithContentsAsync(
            ("NuGet.Config", $"""
                <configuration>
                  <packageSources>
                    <clear />
                    <add key="private_feed" value="{http.BaseUrl.TrimEnd('/')}/index.json" allowInsecureConnections="true" />
                  </packageSources>
                </configuration>
                """)
        );
        var dependencyInfo = new DependencyInfo()
        {
            Name = packageId,
            Version = "1.0.0",
            IsVulnerable = false,
            IgnoredVersions = [],
            Vulnerabilities = [],
        };
        var logger = new TestLogger();
        var nugetContext = new NuGetContext(tempDir.DirectoryPath);
        foreach (var version in new[] { "1.0.0", "1.1.0" })
        {
            var package = MockNuGetPackage.CreateSimplePackage(packageId, version, "net8.0");
            var identity = new PackageIdentity(packageId, NuGetVersion.Parse(version));
            var packagePath = CompatibilityChecker.GetPackagePath(identity, nugetContext);
            using var packageStream = package.GetZipStream();
            using var cacheStream = File.Create(packagePath);
            packageStream.CopyTo(cacheStream);
        }

        // Candidate discovery confirms that the version is available from an allowed source.
        var versionResult = await VersionFinder.GetCandidateVersionsAsync(
            dependencyInfo,
            DateTimeOffset.UtcNow,
            nugetContext,
            logger,
            CancellationToken.None);
        Assert.Contains(NuGetVersion.Parse("1.1.0"), versionResult.GetVersions());

        // Compatibility inspection can then reuse the package archive already downloaded during this job.
        var selectedVersion = await AnalyzeWorker.FindUpdatedVersionAsync(
            ImmutableHashSet.Create(packageId),
            dependencyInfo,
            versionResult,
            [NuGetFramework.Parse("net8.0")],
            findLowestVersion: false,
            DateTimeOffset.UtcNow,
            nugetContext,
            logger,
            candidateValidator: null,
            CancellationToken.None);

        Assert.Equal(NuGetVersion.Parse("1.1.0"), selectedVersion);
        Assert.Equal(0, packageDownloadCount);
    }

    [Fact]
    public async Task SharedPropertyVersionRequiresEveryPackageToBeCompatible()
    {
        using var tempDir = new TemporaryDirectory();
        await UpdateWorkerTestBase.MockNuGetPackagesInDirectory(
            [
                MockNuGetPackage.CreateSimplePackage("Package.A", "1.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Package.A", "2.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Package.A", "3.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Package.B", "1.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Package.B", "2.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Package.B", "3.0.0", "net9.0"),
            ],
            tempDir.DirectoryPath);
        var source = new PackageSource(Path.Join(tempDir.DirectoryPath, "nuget_feed"));
        var versionResult = new VersionResult(NuGetVersion.Parse("1.0.0"));
        versionResult.Add(source, NuGetVersion.Parse("2.0.0"));
        versionResult.Add(source, NuGetVersion.Parse("3.0.0"));
        var nugetContext = new NuGetContext(tempDir.DirectoryPath);
        var dependencyInfo = new DependencyInfo
        {
            Name = "Package.A",
            Version = "1.0.0",
            IsVulnerable = false,
            IgnoredVersions = [],
            Vulnerabilities = [],
        };

        var selectedVersion = await AnalyzeWorker.FindUpdatedVersionAsync(
            ImmutableHashSet.Create("Package.A", "Package.B"),
            dependencyInfo,
            versionResult,
            [NuGetFramework.Parse("net8.0")],
            findLowestVersion: false,
            DateTimeOffset.UtcNow,
            nugetContext,
            new TestLogger(),
            candidateValidator: null,
            CancellationToken.None);

        Assert.Equal(NuGetVersion.Parse("2.0.0"), selectedVersion);
    }

    [Fact]
    public async Task CurrentIncompatiblePackageStillRequiresCompatiblePrimaryCandidate()
    {
        using var tempDir = new TemporaryDirectory();
        await UpdateWorkerTestBase.MockNuGetPackagesInDirectory(
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net9.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "2.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "3.0.0", "net9.0"),
            ],
            tempDir.DirectoryPath);
        var source = new PackageSource(Path.Join(tempDir.DirectoryPath, "nuget_feed"));
        var versionResult = new VersionResult(NuGetVersion.Parse("1.0.0"));
        versionResult.Add(source, NuGetVersion.Parse("2.0.0"));
        versionResult.Add(source, NuGetVersion.Parse("3.0.0"));
        var nugetContext = new NuGetContext(tempDir.DirectoryPath);
        var dependencyInfo = new DependencyInfo
        {
            Name = "Some.Package",
            Version = "1.0.0",
            IsVulnerable = false,
            IgnoredVersions = [],
            Vulnerabilities = [],
        };

        var selectedVersion = await AnalyzeWorker.FindUpdatedVersionAsync(
            ImmutableHashSet.Create("Some.Package"),
            dependencyInfo,
            versionResult,
            [NuGetFramework.Parse("net8.0")],
            findLowestVersion: false,
            DateTimeOffset.UtcNow,
            nugetContext,
            new TestLogger(),
            candidateValidator: null,
            CancellationToken.None);

        Assert.Equal(NuGetVersion.Parse("2.0.0"), selectedVersion);
    }

    [Fact]
    public async Task CachedSiblingPackageMustBeAvailableFromAnAllowedSource()
    {
        using var tempDir = new TemporaryDirectory();
        await UpdateWorkerTestBase.MockNuGetPackagesInDirectory(
            [
                MockNuGetPackage.CreateSimplePackage("Package.A", "1.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Package.A", "2.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Package.A", "3.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Package.B", "1.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Package.B", "2.0.0", "net8.0"),
            ],
            tempDir.DirectoryPath);
        var nugetContext = new NuGetContext(tempDir.DirectoryPath);
        var cachedSibling = MockNuGetPackage.CreateSimplePackage("Package.B", "3.0.0", "net8.0");
        var cachedSiblingPath = CompatibilityChecker.GetPackagePath(
            new PackageIdentity("Package.B", NuGetVersion.Parse("3.0.0")),
            nugetContext);
        using (var packageStream = cachedSibling.GetZipStream())
        using (var cacheStream = File.Create(cachedSiblingPath))
        {
            packageStream.CopyTo(cacheStream);
        }

        var source = nugetContext.PackageSources.Single();
        var versionResult = new VersionResult(NuGetVersion.Parse("1.0.0"));
        versionResult.Add(source, NuGetVersion.Parse("2.0.0"));
        versionResult.Add(source, NuGetVersion.Parse("3.0.0"));
        var dependencyInfo = new DependencyInfo
        {
            Name = "Package.A",
            Version = "1.0.0",
            IsVulnerable = false,
            IgnoredVersions = [],
            Vulnerabilities = [],
        };

        var selectedVersion = await AnalyzeWorker.FindUpdatedVersionAsync(
            ImmutableHashSet.Create("Package.A", "Package.B"),
            dependencyInfo,
            versionResult,
            [NuGetFramework.Parse("net8.0")],
            findLowestVersion: false,
            DateTimeOffset.UtcNow,
            nugetContext,
            new TestLogger(),
            candidateValidator: null,
            CancellationToken.None);

        Assert.Equal(NuGetVersion.Parse("2.0.0"), selectedVersion);
    }

    [Fact]
    public async Task IncompatibleCandidateDoesNotRequestCooldownMetadata()
    {
        using var tempDir = new TemporaryDirectory();
        await UpdateWorkerTestBase.MockNuGetPackagesInDirectory(
            [
                MockNuGetPackage.CreateSimplePackage("Some.Package", "1.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "2.0.0", "net8.0"),
                MockNuGetPackage.CreateSimplePackage("Some.Package", "3.0.0", "net9.0"),
            ],
            tempDir.DirectoryPath);
        var packageMetadataResource = new SelectivePackageMetadataResource(
            NuGetVersion.Parse("3.0.0"));
        var providers = new INuGetResourceProvider[]
        {
            new TestResourceProvider<PackageMetadataResource>(packageMetadataResource),
        }.Concat(Repository.Provider.GetCoreV3().Select(provider => provider.Value));
        using var nugetContext = new NuGetContext(
            tempDir.DirectoryPath,
            sourceRepositoryFactory: source => new SourceRepository(source, providers));
        var dependencyInfo = new DependencyInfo
        {
            Name = "Some.Package",
            Version = "1.0.0",
            IsVulnerable = false,
            IgnoredVersions = [],
            Vulnerabilities = [],
            Cooldown = new Cooldown
            {
                DefaultDays = 1,
                Include = ["Some.Package"],
                Exclude = [],
            },
        };
        var currentTime = DateTimeOffset.UtcNow;
        var versionResult = await VersionFinder.GetCandidateVersionsAsync(
            dependencyInfo,
            currentTime,
            nugetContext,
            new TestLogger(),
            CancellationToken.None);

        var selectedVersion = await AnalyzeWorker.FindUpdatedVersionAsync(
            ImmutableHashSet.Create("Some.Package"),
            dependencyInfo,
            versionResult,
            [NuGetFramework.Parse("net8.0")],
            findLowestVersion: false,
            currentTime,
            nugetContext,
            new TestLogger(),
            candidateValidator: null,
            CancellationToken.None);

        Assert.Equal(NuGetVersion.Parse("2.0.0"), selectedVersion);
        Assert.Equal(["2.0.0"], packageMetadataResource.RequestedVersions);
    }

    [Fact]
    public async Task NuGetSourceDoesNotExist()
    {
        // this test simulates a `NuGet.Config` that points to an internal-only domain that dependabot doesn't have access to
        await TestAnalyzeAsync(
            extraFiles: [
                ("NuGet.Config", """
                    <configuration>
                      <packageSources>
                        <clear />
                        <add key="feed_that_does_not_exist" value="https://this-domain-does-not-exist/nuget/v2" />
                      </packageSources>
                    </configuration>
                    """)
            ],
            discovery: new()
            {
                Path = "/",
                Projects = [
                    new()
                    {
                        FilePath = "./project.csproj",
                        TargetFrameworks = ["net9.0"],
                        Dependencies = [
                            new("Some.Package", "1.0.0", DependencyType.PackageReference),
                        ],
                        ReferencedProjectPaths = [],
                        ImportedFiles = [],
                        AdditionalFiles = [],
                    }
                ]
            },
            dependencyInfo: new()
            {
                Name = "Some.Package",
                Version = "1.0.0",
                IgnoredVersions = [],
                IsVulnerable = false,
                Vulnerabilities = [],
            },
            expectedResult: new()
            {
                CanUpdate = false,
                UpdatedVersion = "1.0.0",
                VersionComesFromMultiDependencyProperty = false,
                UpdatedDependencies = [],
            }
        );
    }

    [Fact]
    public void DeserializeDependencyInfo_UnsupportedIgnoredVersionsAreIgnored()
    {
        // arrange
        // "1.0.0.pre.rc2" isn't a valid NuGet version; ignore that requirement
        var json = """
            {
                "Name": "Some.Package",
                "Version": "1.10.0",
                "IsVulnerable": false,
                "IgnoredVersions": [
                    "> 1.0.0.pre.rc2, < 2",
                    "< 1.0.1"
                ],
                "Vulnerabilities": []
            }
            """;

        // act
        var dependencyInfo = AnalyzeWorker.DeserializeDependencyInfo(json);

        // assert
        Assert.NotNull(dependencyInfo);
        Assert.Equal("Some.Package", dependencyInfo.Name);
        Assert.Equal("1.10.0", dependencyInfo.Version);
        Assert.False(dependencyInfo.IsVulnerable);
        Assert.Single(dependencyInfo.IgnoredVersions);
        Assert.Equal("< 1.0.1", dependencyInfo.IgnoredVersions.Single().ToString());
        Assert.Empty(dependencyInfo.Vulnerabilities);
    }

    [Fact]
    public async Task MisbehavingNuGetFeedDoesNotTakeDownURLDiscovery()
    {
        using var http = TestHttpServer.CreateTestStringServer(url =>
        {
            var uri = new Uri(url, UriKind.Absolute);
            var baseUrl = $"{uri.Scheme}://{uri.Host}:{uri.Port}";
            return uri.PathAndQuery switch
            {
                "/index.json" => (200, $$"""
                    {
                        "version": "3.0.0",
                        "resources": [
                            {
                                "@id": "{{baseUrl}}/download",
                                "@type": "PackageBaseAddress/3.0.0"
                            },
                            {
                                "@id": "{{baseUrl}}/registrations",
                                "@type": "RegistrationsBaseUrl"
                            }
                        ]
                    }
                    """),
                // registration index returns a range with @id but no inlined items;
                // this causes the URL specified in @id to be queried but if that isn't present, the NuGet libraries will eventually throw
                "/registrations/some.package/index.json" => (200, $$"""
                    {
                        "count": 1,
                        "items": [
                            {
                                "@id": "{{baseUrl}}/registrations/some.package/page1.json",
                                "lower": "1.0.0",
                                "upper": "2.0.0"
                            }
                        ]
                    }
                    """),
                _ => (404, "")
            };
        });
        var feedUrl = $"{http.BaseUrl.TrimEnd('/')}/index.json";
        using var tempDir = await TemporaryDirectory.CreateWithContentsAsync(
            ("NuGet.Config", $"""
                <configuration>
                  <packageSources>
                    <clear />
                    <add key="private_feed" value="{feedUrl}" allowInsecureConnections="true" />
                  </packageSources>
                </configuration>
                """)
        );

        var context = new NuGetContext(tempDir.DirectoryPath);
        var infoUrl = await context.GetPackageInfoUrlAsync("some.package", "1.0.0", CancellationToken.None);
        Assert.Null(infoUrl);
    }

    [Fact]
    public async Task GetPackageInfoUrlAsyncFallsBackToMetadataWhenDownloadResourceIsNull()
    {
        var expectedUrl = new Uri("https://example.com/package");
        using var context = await CreateNuGetContextAsync(downloadResource: null, expectedUrl);

        var infoUrl = await context.GetPackageInfoUrlAsync("some.package", "1.0.0", CancellationToken.None);

        Assert.Equal(expectedUrl.ToString(), infoUrl);
    }

    [Fact]
    public async Task GetPackageInfoUrlAsyncFallsBackToMetadataWhenAvailableDownloadHasNoPackageReader()
    {
        var expectedUrl = new Uri("https://example.com/package");
        var downloadResource = new TestDownloadResource(
            new DownloadResourceResult(new MemoryStream(), packageReader: null, source: "test"));
        using var context = await CreateNuGetContextAsync(downloadResource, expectedUrl);

        var infoUrl = await context.GetPackageInfoUrlAsync("some.package", "1.0.0", CancellationToken.None);

        Assert.Equal(expectedUrl.ToString(), infoUrl);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task CompletedPackageInfoLookupsAreCached(bool hasUrl)
    {
        var requestCount = 0;
        var expectedUrl = hasUrl ? new Uri("https://example.com/package") : null;
        using var context = await CreateNuGetContextAsync(null, expectedUrl, (_, _) =>
        {
            requestCount++;
            return Task.CompletedTask;
        });

        var first = await context.GetPackageInfoUrlAsync("Some.Package", "1.0.0", TestContext.Current.CancellationToken);
        var second = await context.GetPackageInfoUrlAsync("some.package", "1.0.0", TestContext.Current.CancellationToken);

        Assert.Equal(expectedUrl?.ToString(), first);
        Assert.Equal(first, second);
        Assert.Equal(1, requestCount);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task FailedPackageInfoLookupsAreRetried(bool cancel)
    {
        var requestCount = 0;
        using var cancellationSource = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        var expectedUrl = new Uri("https://example.com/package");
        using var context = await CreateNuGetContextAsync(null, expectedUrl, (_, token) =>
        {
            if (++requestCount == 1)
            {
                if (cancel)
                {
                    cancellationSource.Cancel();
                    token.ThrowIfCancellationRequested();
                }

                throw new HttpRequestException("Package metadata is unavailable.");
            }

            return Task.CompletedTask;
        });
        var first = context.GetPackageInfoUrlAsync("Some.Package", "1.0.0", cancellationSource.Token);
        if (cancel)
        {
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => first);
        }
        else
        {
            await Assert.ThrowsAsync<HttpRequestException>(() => first);
        }

        var second = await context.GetPackageInfoUrlAsync("Some.Package", "1.0.0", TestContext.Current.CancellationToken);
        var third = await context.GetPackageInfoUrlAsync("Some.Package", "1.0.0", TestContext.Current.CancellationToken);
        Assert.Equal(expectedUrl.ToString(), second);
        Assert.Equal(second, third);
        Assert.Equal(2, requestCount);
    }

    private static async Task<NuGetContext> CreateNuGetContextAsync(
        DownloadResource? downloadResource,
        Uri? projectUrl,
        Func<PackageIdentity, CancellationToken, Task>? beforeGetMetadata = null)
    {
        using var tempDir = await TemporaryDirectory.CreateWithContentsAsync(
            ("NuGet.Config", """
                <configuration>
                  <packageSources>
                    <clear />
                    <add key="test" value="https://example.com/v3/index.json" />
                  </packageSources>
                </configuration>
                """)
        );

        return new NuGetContext(
            tempDir.DirectoryPath,
            sourceRepositoryFactory: source => new SourceRepository(
                source,
                [
                    new TestResourceProvider<MetadataResource>(new TestMetadataResource()),
                    new TestResourceProvider<DownloadResource>(downloadResource),
                    new TestResourceProvider<PackageMetadataResource>(new TestPackageMetadataResource(projectUrl, beforeGetMetadata)),
                ]));
    }

    private sealed class TestResourceProvider<TResource>(TResource? resource) : INuGetResourceProvider
        where TResource : class, INuGetResource
    {
        public Type ResourceType => typeof(TResource);
        public string Name => typeof(TResource).Name;
        public IEnumerable<string> Before => [];
        public IEnumerable<string> After => [];

        public Task<Tuple<bool, INuGetResource?>> TryCreate(SourceRepository source, CancellationToken token) =>
            Task.FromResult(Tuple.Create(true, (INuGetResource?)resource));
    }

    private sealed class TestMetadataResource : MetadataResource
    {
        public override Task<bool> Exists(
            PackageIdentity identity,
            bool includeUnlisted,
            SourceCacheContext sourceCacheContext,
            NuGet.Common.ILogger log,
            CancellationToken token) => Task.FromResult(true);

        public override Task<bool> Exists(
            string packageId,
            bool includePrerelease,
            bool includeUnlisted,
            SourceCacheContext sourceCacheContext,
            NuGet.Common.ILogger log,
            CancellationToken token) => Task.FromResult(true);

        public override Task<IEnumerable<NuGetVersion>> GetVersions(
            string packageId,
            bool includePrerelease,
            bool includeUnlisted,
            SourceCacheContext sourceCacheContext,
            NuGet.Common.ILogger log,
            CancellationToken token) => Task.FromResult<IEnumerable<NuGetVersion>>([]);

        public override Task<IEnumerable<KeyValuePair<string, NuGetVersion>>> GetLatestVersions(
            IEnumerable<string> packageIds,
            bool includePrerelease,
            bool includeUnlisted,
            SourceCacheContext sourceCacheContext,
            NuGet.Common.ILogger log,
            CancellationToken token) => Task.FromResult<IEnumerable<KeyValuePair<string, NuGetVersion>>>([]);
    }

    private sealed class TestDownloadResource(DownloadResourceResult result) : DownloadResource
    {
        public override Task<DownloadResourceResult> GetDownloadResourceResultAsync(
            PackageIdentity identity,
            PackageDownloadContext downloadContext,
            string globalPackagesFolder,
            NuGet.Common.ILogger logger,
            CancellationToken token) => Task.FromResult(result);
    }

    private sealed class TestPackageMetadataResource(
        Uri? projectUrl,
        Func<PackageIdentity, CancellationToken, Task>? beforeGetMetadata = null) : PackageMetadataResource
    {
        public override Task<IEnumerable<IPackageSearchMetadata>> GetMetadataAsync(
            string packageId,
            bool includePrerelease,
            bool includeUnlisted,
            SourceCacheContext sourceCacheContext,
            NuGet.Common.ILogger log,
            CancellationToken token) => Task.FromResult<IEnumerable<IPackageSearchMetadata>>([]);

        public override async Task<IPackageSearchMetadata> GetMetadataAsync(
            PackageIdentity package,
            SourceCacheContext sourceCacheContext,
            NuGet.Common.ILogger log,
            CancellationToken token)
        {
            if (beforeGetMetadata is not null)
            {
                await beforeGetMetadata(package, token);
            }

            return new PackageSearchMetadataBuilder.ClonedPackageSearchMetadata
            {
                Identity = package,
                ProjectUrl = projectUrl,
            };
        }
    }

    private sealed class SelectivePackageMetadataResource(NuGetVersion failingVersion) : PackageMetadataResource
    {
        private readonly List<string> _requestedVersions = [];

        public ImmutableArray<string> RequestedVersions => [.. _requestedVersions];

        public override Task<IEnumerable<IPackageSearchMetadata>> GetMetadataAsync(
            string packageId,
            bool includePrerelease,
            bool includeUnlisted,
            SourceCacheContext sourceCacheContext,
            NuGet.Common.ILogger log,
            CancellationToken token) => throw new NotImplementedException();

        public override Task<IPackageSearchMetadata> GetMetadataAsync(
            PackageIdentity package,
            SourceCacheContext sourceCacheContext,
            NuGet.Common.ILogger log,
            CancellationToken token)
        {
            _requestedVersions.Add(package.Version.ToString());
            if (package.Version == failingVersion)
            {
                throw new InvalidDataException("Metadata should not be requested for an incompatible candidate.");
            }

            return Task.FromResult<IPackageSearchMetadata>(
                new PackageSearchMetadataBuilder.ClonedPackageSearchMetadata
                {
                    Identity = package,
                    Published = DateTimeOffset.UtcNow.AddDays(-2),
                });
        }
    }
}
