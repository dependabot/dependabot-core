using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace NuGetUpdater.Core.Run;

public class HttpApiHandler : IApiHandler, IApiRetryDelayProvider
{
    private static readonly HttpClient HttpClient = new();

    public static readonly JsonSerializerOptions SerializerOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        Converters = { new JsonStringEnumConverter() },
    };

    private readonly string _apiUrl;
    private readonly string _jobId;
    private readonly string? _jobToken;
    private readonly Func<TimeSpan, Task> _retryDelay;

    public HttpApiHandler(string apiUrl, string jobId)
        : this(apiUrl, jobId, Task.Delay)
    {
    }

    internal HttpApiHandler(string apiUrl, string jobId, Func<TimeSpan, Task> retryDelay)
        : this(apiUrl, jobId, Environment.GetEnvironmentVariable("DEPENDABOT_JOB_TOKEN"), retryDelay)
    {
    }

    internal HttpApiHandler(string apiUrl, string jobId, string? jobToken, Func<TimeSpan, Task> retryDelay)
    {
        _apiUrl = apiUrl.TrimEnd('/');
        _jobId = jobId;
        _jobToken = jobToken;
        _retryDelay = retryDelay;
    }

    Task IApiRetryDelayProvider.DelayAsync(TimeSpan delay) => _retryDelay(delay);

    public async Task SendAsync(string endpoint, object body, string method)
    {
        var uri = $"{_apiUrl}/update_jobs/{_jobId}/{endpoint}";
        var payload = Serialize(body);
        var content = new StringContent(payload, Encoding.UTF8, "application/json");
        var httpMethod = new HttpMethod(method);
        var message = new HttpRequestMessage(httpMethod, uri)
        {
            Content = content
        };
        if (!string.IsNullOrEmpty(_jobToken))
        {
            // the raw job token, matching the Ruby updater's API client
            message.Headers.TryAddWithoutValidation("Authorization", _jobToken);
        }

        var response = await HttpClient.SendAsync(message);
        if (!response.IsSuccessStatusCode)
        {
            var responseContent = await response.Content.ReadAsStringAsync();
            throw new HttpApiException(method, endpoint, response.StatusCode, responseContent);
        }
    }

    internal static string Serialize(object body)
    {
        var wrappedBody = new
        {
            Data = body
        };
        var payload = JsonSerializer.Serialize(wrappedBody, SerializerOptions);
        return payload;
    }
}
