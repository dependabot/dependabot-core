using System.Net;
using System.Net.Sockets;
using System.Text;

using NuGet;
using NuGet.Versioning;

using NuGetUpdater.Core.Utilities;

namespace NuGetUpdater.Core.Test
{
    public class TestHttpServer : IDisposable
    {
        private readonly Func<HttpListenerRequest, (int, byte[]?)> _requestHandler;
        private readonly HttpListener _listener;
        private bool _runServer = true;

        public string BaseUrl { get; }

        private TestHttpServer(string baseurl, Func<HttpListenerRequest, (int, byte[]?)> requestHandler)
        {
            BaseUrl = baseurl;
            _requestHandler = requestHandler;
            _listener = new HttpListener();
            _listener.Prefixes.Add(baseurl);
        }

        private void Start()
        {
            _listener.Start();
            Task.Factory.StartNew(HandleResponses);
        }

        public void Dispose()
        {
            _runServer = false;
            _listener.Stop();
        }

        public string GetPackageFeedIndex() => BaseUrl.TrimEnd('/') + "/index.json";

        private async Task HandleResponses()
        {
            while (_runServer)
            {
                var context = await _listener.GetContextAsync();
                var (statusCode, response) = _requestHandler(context.Request);
                context.Response.StatusCode = statusCode;
                if (response is not null)
                {
                    await context.Response.OutputStream.WriteAsync(response);
                }

                context.Response.Close();
            }
        }

        private static readonly object PortGate = new();

        public static TestHttpServer CreateTestServer(Func<string, (int, byte[])> requestHandler)
        {
            return CreateTestServer((method, url) => requestHandler(url));
        }

        public static TestHttpServer CreateTestServer(Func<string, string, (int, byte[]?)> requestHandler)
        {
            return CreateTestRequestServer(request => requestHandler(request.HttpMethod, request.Url!.AbsoluteUri));
        }

        public static TestHttpServer CreateTestRequestServer(Func<HttpListenerRequest, (int, byte[]?)> requestHandler)
        {
            // static lock to ensure the port is not recycled after `FindFreePort()` and before we can start the real server
            lock (PortGate)
            {
                var port = FindFreePort();
                var baseUrl = $"http://localhost:{port}/";
                var server = new TestHttpServer(baseUrl, requestHandler);
                server.Start();
                return server;
            }
        }

        public static TestHttpServer CreateTestStringServer(Func<string, (int, string)> requestHandler)
        {
            return CreateTestStringServer((method, url) => requestHandler(url));
        }

        public static TestHttpServer CreateTestStringServer(Func<string, string, (int, string)> requestHandler)
        {
            Func<string, string, (int, byte[]?)> bytesRequestHandler = (method, url) =>
            {
                var (statusCode, response) = requestHandler(method, url);
                return (statusCode, Encoding.UTF8.GetBytes(response));
            };
            return CreateTestServer(bytesRequestHandler);
        }

        public static TestHttpServer CreateTestNuGetFeed(params MockNuGetPackage[] packages)
        {
            var packageVersions = new Dictionary<string, HashSet<NuGetVersion>>(StringComparer.OrdinalIgnoreCase);
            foreach (var package in packages)
            {
                var versions = packageVersions.GetOrAdd(package.Id, () => new HashSet<NuGetVersion>());
                var version = NuGetVersion.Parse(package.Version);
                versions.Add(version);
            }

            var responses = new Dictionary<string, byte[]>();
            foreach (var kvp in packageVersions)
            {
                var packageId = kvp.Key;
                var versions = kvp.Value.OrderBy(v => v).ToArray();

                // registration
                var registrationUrl = $"/registrations/{packageId.ToLowerInvariant()}/index.json";
                var registrationContent = $$"""
                {
                  "count": {{versions.Length}},
                  "items": [
                    {
                      "lower": "{{versions.First()}}",
                      "upper": "{{versions.Last()}}",
                      "items": [
                        {{string.Join(",\n", versions.Select(v => $$"""
                                                               {
                                                                 "catalogEntry": {
                                                                   "version": "{{v}}"
                                                                 }
                                                               }
                                                               """))}}
                      ]
                    }
                  ]
                }
                """;
                responses[registrationUrl] = Encoding.UTF8.GetBytes(registrationContent);

                // download
                var downloadUrl = $"/download/{packageId.ToLowerInvariant()}/index.json";
                var downloadContent = $$"""
                {
                  "versions": [{{string.Join(", ", versions.Select(v => $"\"{v}\""))}}]
                }
                """;
                responses[downloadUrl] = Encoding.UTF8.GetBytes(downloadContent);

                // nupkg
                foreach (var package in packages.Where(p => p.Id.Equals(packageId, StringComparison.OrdinalIgnoreCase)))
                {
                    var id = packageId.ToLowerInvariant();
                    var v = package.Version.ToLowerInvariant();
                    var nupkgUrl = $"/download/{id}/{v}/{id}.{v}.nupkg";
                    var nupkgContent = package.GetZipStream().ReadAllBytes();
                    responses[nupkgUrl] = nupkgContent;
                }
            }

            (int, byte[]) HttpHandler(string uriString)
            {
                var uri = new Uri(uriString, UriKind.Absolute);
                var baseUrl = $"{uri.Scheme}://{uri.Host}:{uri.Port}";
                if (uri.PathAndQuery == "/index.json")
                {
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
                }

                if (responses.TryGetValue(uri.PathAndQuery, out var response))
                {
                    return (200, response);
                }

                return (404, Encoding.UTF8.GetBytes("{}"));
            }

            var server = CreateTestServer((method, url) => HttpHandler(url));
            return server;
        }

        public static TestHttpServer CreateTestNuGetV2Feed(params MockNuGetPackage[] packages)
        {
            var packagesByNameVersion = packages.ToDictionary(
                p => (p.Id.ToLowerInvariant(), p.Version.ToLowerInvariant()),
                p => p);
            var packagesByName = packages
                .GroupBy(p => p.Id, StringComparer.OrdinalIgnoreCase)
                .ToDictionary(g => g.Key.ToLowerInvariant(), g => g.ToArray());

            (int, byte[]) HttpHandler(string uriString)
            {
                var uri = new Uri(uriString, UriKind.Absolute);
                var baseUrl = $"{uri.Scheme}://{uri.Host}:{uri.Port}";

                // FindPackagesById
                if (uri.AbsolutePath.TrimEnd('/').Equals("/FindPackagesById()", StringComparison.OrdinalIgnoreCase) ||
                    uri.AbsolutePath.TrimEnd('/').Equals("/FindPackagesById", StringComparison.OrdinalIgnoreCase))
                {
                    // parse "id" from query string like "?id='Package.Name'"
                    var queryString = uri.Query.TrimStart('?');
                    var id = "";
                    foreach (var part in queryString.Split('&'))
                    {
                        var kvp = part.Split('=', 2);
                        if (kvp.Length == 2 && kvp[0].Equals("id", StringComparison.OrdinalIgnoreCase))
                        {
                            id = Uri.UnescapeDataString(kvp[1]).Trim('\'');
                            break;
                        }
                    }

                    var key = id.ToLowerInvariant();
                    var matchedPackages = packagesByName.GetValueOrDefault(key) ?? [];

                    var entries = string.Join("\n", matchedPackages.Select(p => $$"""
                        <entry>
                          <id>{{baseUrl}}/Packages(Id='{{p.Id}}',Version='{{p.Version}}')</id>
                          <title type="text">{{p.Id}}</title>
                          <content type="application/zip" src="{{baseUrl}}/package/{{p.Id.ToLowerInvariant()}}/{{p.Version.ToLowerInvariant()}}" />
                          <m:properties>
                            <d:Id>{{p.Id}}</d:Id>
                            <d:Version>{{p.Version}}</d:Version>
                            <d:IsPrerelease m:type="Edm.Boolean">false</d:IsPrerelease>
                            <d:Listed m:type="Edm.Boolean">true</d:Listed>
                          </m:properties>
                        </entry>
                        """));

                    var atomFeed = $$"""
                        <?xml version="1.0" encoding="utf-8"?>
                        <feed xml:base="{{baseUrl}}" xmlns="http://www.w3.org/2005/Atom" xmlns:d="http://schemas.microsoft.com/ado/2007/08/dataservices" xmlns:m="http://schemas.microsoft.com/ado/2007/08/dataservices/metadata">
                          <id>{{baseUrl}}/FindPackagesById</id>
                          <title type="text">FindPackagesById</title>
                          {{entries}}
                        </feed>
                        """;
                    return (200, Encoding.UTF8.GetBytes(atomFeed));
                }

                // Package download
                if (uri.AbsolutePath.StartsWith("/package/", StringComparison.OrdinalIgnoreCase))
                {
                    var parts = uri.AbsolutePath.Split('/', StringSplitOptions.RemoveEmptyEntries);
                    if (parts.Length >= 3)
                    {
                        var pkgKey = (parts[1].ToLowerInvariant(), parts[2].ToLowerInvariant());
                        if (packagesByNameVersion.TryGetValue(pkgKey, out var package))
                        {
                            return (200, package.GetZipStream().ReadAllBytes());
                        }
                    }
                }

                return (404, Encoding.UTF8.GetBytes("Not Found"));
            }

            var server = CreateTestServer((method, url) => HttpHandler(url));
            return server;
        }

        public string GetV2FeedUrl() => BaseUrl.TrimEnd('/');

        private static int FindFreePort()
        {
            var tcpListener = new TcpListener(IPAddress.Loopback, 0);
            tcpListener.Start();
            var port = ((IPEndPoint)tcpListener.LocalEndpoint).Port;
            tcpListener.Stop();
            return port;
        }
    }
}
