using NuGet.Versioning;

using NuGetUpdater.Core.Run;
using NuGetUpdater.Core.Run.ApiModel;

using Xunit;

namespace NuGetUpdater.Core.Test.Run;

public class RunWorkerTests
{
    public class ResolveRootDirectories : TestBase
    {
        [Fact]
        public async Task KeepsRootDirectoryMapWhenDirectoriesAreUnchanged()
        {
            // /app's solution includes one of /lib's projects and the other stands alone, so /lib resolves to /app as
            // well as itself; the resolved directories are still [/app, /lib], and the handlers need the map anyway
            using var temp = await TemporaryDirectory.CreateWithContentsAsync(
                ("app/app.sln", """
                    Microsoft Visual Studio Solution File, Format Version 12.00
                    Project("{FAE04EC0-301F-11D3-BF4B-00C04F79EFBC}") = "Shared", "..\lib\shared.csproj", "{00000000-0000-0000-0000-000000000001}"
                    EndProject
                    """),
                ("lib/shared.csproj", "<Project Sdk=\"Microsoft.NET.Sdk\" />"),
                ("lib/standalone.csproj", "<Project Sdk=\"Microsoft.NET.Sdk\" />")
            );
            var logger = new TestLogger();
            var worker = new RunWorker(
                "TEST-JOB-ID",
                new TestApiHandler(),
                new TestDiscoveryWorker(_ => throw new NotImplementedException()),
                new TestAnalyzeWorker(_ => throw new NotImplementedException()),
                new TestUpdaterWorker(_ => throw new NotImplementedException()),
                logger);
            var job = new Job()
            {
                Source = new()
                {
                    Provider = "github",
                    Repo = "test/repo",
                    Directories = ["/app", "/lib"],
                },
                ExistingGroupPullRequests = [
                    new()
                    {
                        DependencyGroupName = "other_group",
                        Dependencies = [
                            new() { DependencyName = "Some.Dependency", DependencyVersion = NuGetVersion.Parse("2.0.0"), Directory = "/lib" },
                        ]
                    },
                ],
            };

            var resolvedJob = await worker.ResolveRootDirectoriesAsync(job, temp.DirectoryPath);

            Assert.Equal(["/app", "/lib"], resolvedJob.Source.Directories!);
            Assert.Equal(["/app"], resolvedJob.RootDirectoriesByOriginalDirectory["/app"]);
            Assert.Equal(["/app", "/lib"], resolvedJob.RootDirectoriesByOriginalDirectory["/lib"]);

            // the shared /lib project is updated under /app, so the other group's pull request for /lib covers it
            Assert.True(resolvedJob.IsDependencyInOtherGroupPullRequest("Some.Dependency", "/app", "test_group"));
        }

        [Fact]
        public async Task KeepsConfiguredDirectoriesThatNoLongerExist()
        {
            // /lib resolves to /app, so the job's directories are replaced; /deleted isn't in the repository any more, but
            // the group's open pull request still covers it
            using var temp = await TemporaryDirectory.CreateWithContentsAsync(
                ("app/app.sln", """
                    Microsoft Visual Studio Solution File, Format Version 12.00
                    Project("{FAE04EC0-301F-11D3-BF4B-00C04F79EFBC}") = "Shared", "..\lib\shared.csproj", "{00000000-0000-0000-0000-000000000001}"
                    EndProject
                    """),
                ("lib/shared.csproj", "<Project Sdk=\"Microsoft.NET.Sdk\" />")
            );
            var worker = new RunWorker(
                "TEST-JOB-ID",
                new TestApiHandler(),
                new TestDiscoveryWorker(_ => throw new NotImplementedException()),
                new TestAnalyzeWorker(_ => throw new NotImplementedException()),
                new TestUpdaterWorker(_ => throw new NotImplementedException()),
                new TestLogger());
            var job = new Job()
            {
                Source = new()
                {
                    Provider = "github",
                    Repo = "test/repo",
                    Directories = ["/lib", "/deleted"],
                },
            };

            var resolvedJob = await worker.ResolveRootDirectoriesAsync(job, temp.DirectoryPath);

            Assert.Equal(["/app"], resolvedJob.Source.Directories!);
            Assert.Equal(["/deleted", "/lib"], resolvedJob.GetConfiguredDirectories().Distinct().Order(StringComparer.Ordinal));
        }
    }

    public class AddInsecureConnectionsAttribute
    {
        [Theory]
        [MemberData(nameof(TestData))]
        public void CorrectlyPatchesNuGetConfig(string testName, string input, string expected)
        {
            _ = testName; // used for test display only

            var result = RunWorker.AddInsecureConnectionsAttribute(input);

            Assert.Equal(expected.ReplaceLineEndings("\n"), result.ReplaceLineEndings("\n"));
        }

        public static TheoryData<string, string, string> TestData => new()
        {
            {
                // testName
                "adds attribute to http source",
                // input
                """
                <configuration>
                  <packageSources>
                    <add key="local" value="http://localhost:8080/index.json" />
                  </packageSources>
                </configuration>
                """,
                // expected
                """
                <configuration>
                  <packageSources>
                    <add key="local" value="http://localhost:8080/index.json" allowInsecureConnections="true" />
                  </packageSources>
                </configuration>
                """
            },
            {
                // testName
                "does not add attribute to https source",
                // input
                """
                <configuration>
                  <packageSources>
                    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" />
                  </packageSources>
                </configuration>
                """,
                // expected
                """
                <configuration>
                  <packageSources>
                    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" />
                  </packageSources>
                </configuration>
                """
            },
            {
                // testName
                "does not add attribute to local path source",
                // input
                """
                <configuration>
                  <packageSources>
                    <add key="local" value="../local-feed" />
                  </packageSources>
                </configuration>
                """,
                // expected
                """
                <configuration>
                  <packageSources>
                    <add key="local" value="../local-feed" />
                  </packageSources>
                </configuration>
                """
            },
            {
                // testName
                "does not duplicate existing attribute on http source",
                // input
                """
                <configuration>
                  <packageSources>
                    <add key="local" value="http://internal-server/nuget" allowInsecureConnections="false" />
                  </packageSources>
                </configuration>
                """,
                // expected
                """
                <configuration>
                  <packageSources>
                    <add key="local" value="http://internal-server/nuget" allowInsecureConnections="false" />
                  </packageSources>
                </configuration>
                """
            },
            {
                // testName
                "handles multiple sources with mixed protocols",
                // input
                """
                <configuration>
                  <packageSources>
                    <clear />
                    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" />
                    <add key="private" value="https://pkgs.dev.azure.com/org/_packaging/feed/nuget/v3/index.json" />
                    <add key="local" value="http://internal-server/nuget" />
                    <add key="disk" value="C:\packages" />
                  </packageSources>
                </configuration>
                """,
                // expected
                """
                <configuration>
                  <packageSources>
                    <clear />
                    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" />
                    <add key="private" value="https://pkgs.dev.azure.com/org/_packaging/feed/nuget/v3/index.json" />
                    <add key="local" value="http://internal-server/nuget" allowInsecureConnections="true" />
                    <add key="disk" value="C:\packages" />
                  </packageSources>
                </configuration>
                """
            },
            {
                // testName
                "preserves package source mappings",
                // input
                """
                <configuration>
                  <packageSources>
                    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" />
                    <add key="private" value="http://internal-server/nuget/v3/index.json" />
                  </packageSources>
                  <packageSourceMapping>
                    <packageSource key="nuget.org">
                      <package pattern="*" />
                    </packageSource>
                    <packageSource key="private">
                      <package pattern="Contoso.*" />
                    </packageSource>
                  </packageSourceMapping>
                </configuration>
                """,
                // expected
                """
                <configuration>
                  <packageSources>
                    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" />
                    <add key="private" value="http://internal-server/nuget/v3/index.json" allowInsecureConnections="true" />
                  </packageSources>
                  <packageSourceMapping>
                    <packageSource key="nuget.org">
                      <package pattern="*" />
                    </packageSource>
                    <packageSource key="private">
                      <package pattern="Contoso.*" />
                    </packageSource>
                  </packageSourceMapping>
                </configuration>
                """
            },
            {
                // testName
                "preserves other config sections",
                // input
                """
                <configuration>
                  <packageSources>
                    <add key="local" value="http://internal-server/nuget" />
                  </packageSources>
                  <disabledPackageSources>
                    <add key="private" value="true" />
                  </disabledPackageSources>
                  <config>
                    <add key="globalPackagesFolder" value=".\packages" />
                  </config>
                  <packageRestore>
                    <add key="enabled" value="True" />
                  </packageRestore>
                </configuration>
                """,
                // expected
                """
                <configuration>
                  <packageSources>
                    <add key="local" value="http://internal-server/nuget" allowInsecureConnections="true" />
                  </packageSources>
                  <disabledPackageSources>
                    <add key="private" value="true" />
                  </disabledPackageSources>
                  <config>
                    <add key="globalPackagesFolder" value=".\packages" />
                  </config>
                  <packageRestore>
                    <add key="enabled" value="True" />
                  </packageRestore>
                </configuration>
                """
            },
            {
                // testName
                "handles no packageSources element",
                // input
                """
                <configuration>
                  <config>
                    <add key="globalPackagesFolder" value=".\packages" />
                  </config>
                </configuration>
                """,
                // expected
                """
                <configuration>
                  <config>
                    <add key="globalPackagesFolder" value=".\packages" />
                  </config>
                </configuration>
                """
            },
            {
                // testName
                "handles empty packageSources",
                // input
                """
                <configuration>
                  <packageSources>
                    <clear />
                  </packageSources>
                </configuration>
                """,
                // expected
                """
                <configuration>
                  <packageSources>
                    <clear />
                  </packageSources>
                </configuration>
                """
            },
            {
                // testName
                "preserves package source credentials",
                // input
                """
                <configuration>
                  <packageSources>
                    <add key="private" value="http://internal-server/nuget/v3/index.json" />
                  </packageSources>
                  <packageSourceCredentials>
                    <private>
                      <add key="Username" value="user" />
                      <add key="ClearTextPassword" value="token" />
                    </private>
                  </packageSourceCredentials>
                </configuration>
                """,
                // expected
                """
                <configuration>
                  <packageSources>
                    <add key="private" value="http://internal-server/nuget/v3/index.json" allowInsecureConnections="true" />
                  </packageSources>
                  <packageSourceCredentials>
                    <private>
                      <add key="Username" value="user" />
                      <add key="ClearTextPassword" value="token" />
                    </private>
                  </packageSourceCredentials>
                </configuration>
                """
            },
            {
                // testName
                "handles config with XML declaration",
                // input
                """
                <?xml version="1.0" encoding="utf-8"?>
                <configuration>
                  <packageSources>
                    <add key="local" value="http://internal-server/nuget" />
                  </packageSources>
                </configuration>
                """,
                // expected
                """
                <?xml version="1.0" encoding="utf-8"?>
                <configuration>
                  <packageSources>
                    <add key="local" value="http://internal-server/nuget" allowInsecureConnections="true" />
                  </packageSources>
                </configuration>
                """
            },
        };
    }
}

