using System.Collections.Immutable;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;

namespace NuGetUpdater.Core;

internal static class PathHelper
{
    private static readonly EnumerationOptions _caseInsensitiveEnumerationOptions = new()
    {
        MatchCasing = MatchCasing.CaseInsensitive,
    };

    private static readonly EnumerationOptions _caseSensitiveEnumerationOptions = new()
    {
        MatchCasing = MatchCasing.CaseSensitive,
    };

    public static string JoinPath(string? path1, string path2)
    {
        // don't root out the second path
        if (path2.StartsWith('/'))
        {
            path2 = path2[1..];
        }

        return path1 is null
            ? path2
            : Path.Combine(path1, path2);
    }

    public static string EnsurePrefix(this string s, string prefix) => s.StartsWith(prefix) ? s : prefix + s;

    public static string EnsureSuffix(this string s, string suffix) => s.EndsWith(suffix) ? s : s + suffix;

    public static string NormalizePathToUnix(this string path) => path.Replace("\\", "/");

    public static string NormalizeUnixPathParts(this string path)
    {
        var parts = path.Split('/');
        var resultantParts = new List<string>();
        foreach (var part in parts)
        {
            switch (part)
            {
                case "":
                case ".":
                    break;
                case "..":
                    if (resultantParts.Count > 0)
                    {
                        resultantParts.RemoveAt(resultantParts.Count - 1);
                    }
                    break;
                default:
                    resultantParts.Add(part);
                    break;
            }
        }

        var result = string.Join("/", resultantParts);
        if (path.StartsWith("/") && !result.StartsWith("/"))
        {
            result = "/" + result;
        }

        return result;
    }

    public static string FullyNormalizedRootedPath(this string path)
    {
        var normalizedPath = path.NormalizePathToUnix().NormalizeUnixPathParts();
        if (RuntimeInformation.IsOSPlatform(OSPlatform.Windows) && Regex.IsMatch(normalizedPath, @"^[a-z]:", RegexOptions.IgnoreCase))
        {
            // Windows path is ready to go
            return normalizedPath;
        }

        return normalizedPath.EnsurePrefix("/");
    }

    public static string GetFullPathFromRelative(string rootPath, string relativePath)
        => Path.GetFullPath(JoinPath(rootPath, relativePath.NormalizePathToUnix()));

    /// <summary>
    /// Returns the directory of <paramref name="filePath"/> as a unix-style path relative to
    /// <paramref name="rootPath"/>, prefixed with "/".  When the file is directly inside the
    /// root, the result is "/".
    /// </summary>
    public static string GetRelativeDirectoryOf(string filePath, string rootPath)
    {
        var directory = Path.GetDirectoryName(filePath)!;
        var relative = Path.GetRelativePath(rootPath, directory).NormalizePathToUnix();
        return relative == "." ? "/" : "/" + relative;
    }

    public static string[] GetAllDirectoriesToRoot(string initialDirectoryPath, string rootDirectoryPath)
    {
        var candidatePaths = new List<string>();
        var rootDirectory = new DirectoryInfo(rootDirectoryPath);
        var candidateDirectory = new DirectoryInfo(initialDirectoryPath);
        while (candidateDirectory.FullName != rootDirectory.FullName)
        {
            candidatePaths.Add(candidateDirectory.FullName);
            candidateDirectory = candidateDirectory.Parent;
            if (candidateDirectory is null)
            {
                break;
            }
        }

        candidatePaths.Add(rootDirectoryPath);
        return candidatePaths.ToArray();
    }

    /// <summary>
    /// Resolves the case of the file path in a case-insensitive manner. Returns null if the file path is not found. file path must be a full path inside the repoRootPath.
    /// </summary>
    /// <param name="filePath">The file path to resolve.</param>
    /// <param name="repoRootPath">The root path of the repository.</param>
    public static List<string>? ResolveCaseInsensitivePathsInsideRepoRoot(string filePath, string repoRootPath)
    {
        if (string.IsNullOrEmpty(filePath) || string.IsNullOrEmpty(repoRootPath))
        {
            return null; // Invalid input
        }

        // Normalize paths
        var normalizedFilePath = filePath.FullyNormalizedRootedPath();
        var normalizedRepoRoot = repoRootPath.FullyNormalizedRootedPath();

        // Ensure the file path starts with the repo root path
        if (!normalizedFilePath.StartsWith(normalizedRepoRoot + "/", StringComparison.OrdinalIgnoreCase))
        {
            return null; // filePath is outside of repoRootPath
        }

        // Start resolving from the root path
        var currentPaths = new List<string> { normalizedRepoRoot };
        var relativePath = normalizedFilePath.Substring(normalizedRepoRoot.Length).TrimStart('/');

        foreach (var part in relativePath.Split('/'))
        {
            if (string.IsNullOrEmpty(part))
            {
                continue;
            }

            var nextPaths = new List<string>();

            // Iterate through all current paths to find matches for the current part
            foreach (var currentPath in currentPaths)
            {
                var matches = Directory
                    .EnumerateFileSystemEntries(currentPath)
                    .Where(entry => string.Equals(Path.GetFileName(entry), part, StringComparison.OrdinalIgnoreCase));

                nextPaths.AddRange(matches);
            }

            if (!nextPaths.Any())
            {
                return null; // Part of the path does not exist
            }

            currentPaths = nextPaths;
        }

        // Normalize all resulting paths to Unix format
        return currentPaths.Select(path => path.NormalizePathToUnix()).OrderBy(path => path, StringComparer.Ordinal).ToList();
    }

    /// <summary>
    /// Check in every directory from <paramref name="initialPath"/> up to <paramref name="rootPath"/> for the file specified in <paramref name="fileName"/>.
    /// </summary>
    /// <returns>The path of the found file or null.</returns>
    public static string? GetFileInDirectoryOrParent(string initialPath, string rootPath, string fileName, bool caseSensitive = true)
    {
        if (File.Exists(initialPath))
        {
            initialPath = Path.GetDirectoryName(initialPath)!;
        }

        var candidatePaths = GetAllDirectoriesToRoot(initialPath, rootPath);
        foreach (var candidatePath in candidatePaths)
        {
            try
            {
                var files = Directory.EnumerateFiles(candidatePath, fileName, caseSensitive ? _caseSensitiveEnumerationOptions : _caseInsensitiveEnumerationOptions);

                if (files.Any())
                {
                    return files.First();
                }
            }
            catch (DirectoryNotFoundException)
            {
                // When searching for a file in a directory that doesn't exist, Directory.EnumerateFiles throws a DirectoryNotFoundException.
            }
        }

        return null;
    }

    public static void CopyDirectory(string sourceDirectory, string destinationDirectory)
    {
        var sourceDirInfo = new DirectoryInfo(sourceDirectory);
        var destinationDirInfo = new DirectoryInfo(destinationDirectory);

        if (!sourceDirInfo.Exists)
        {
            throw new DirectoryNotFoundException($"Source directory does not exist or could not be found: {sourceDirectory}");
        }

        if (!destinationDirInfo.Exists)
        {
            destinationDirInfo.Create();
        }

        foreach (var file in sourceDirInfo.EnumerateFiles())
        {
            file.CopyTo(Path.Combine(destinationDirectory, file.Name), true);
        }

        foreach (var subDir in sourceDirInfo.EnumerateDirectories())
        {
            var newDestinationDir = Path.Combine(destinationDirectory, subDir.Name);
            CopyDirectory(subDir.FullName, newDestinationDir);
        }
    }

    public static bool IsSubdirectoryOf(string parentDirectory, string childDirectory)
    {
        var parentDirInfo = new DirectoryInfo(parentDirectory);
        var childDirInfo = new DirectoryInfo(childDirectory);

        while (childDirInfo.Parent is not null)
        {
            if (childDirInfo.Parent.FullName == parentDirInfo.FullName)
            {
                return true;
            }

            childDirInfo = childDirInfo.Parent;
        }

        return false;
    }

    public static bool IsFileUnderDirectory(DirectoryInfo directory, FileInfo candidateFile)
    {
        // n.b., using `DirectoryInfo` and `FileInfo` here to ensure that the callsite doesn't get confused with just strings
        // the paths are then normalized to make the comparison easier.
        var directoryPath = directory.FullName.NormalizePathToUnix();
        if (!directoryPath.EndsWith("/"))
        {
            // ensuring a trailing slash means we can do a simple string check later on
            directoryPath += "/";
        }
        var candidateFilePath = candidateFile.FullName.NormalizePathToUnix();

        return candidateFilePath.StartsWith(directoryPath);
    }

    public static ImmutableArray<string> GetMatchingDirectoriesUnder(string rootDirectory, string searchPattern, bool caseSensitive)
    {
        searchPattern = NormalizeDirectorySearchPattern(searchPattern);
        var pattern = GetDirectorySearchRegex(searchPattern, caseSensitive);

        // find all directories
        var allDirectories = Directory.EnumerateDirectories(rootDirectory, "*", SearchOption.AllDirectories)
            .Select(d => Path.GetRelativePath(rootDirectory, d).NormalizePathToUnix())
            .ToImmutableArray();

        // filter
        var matchingDirectories = allDirectories.Where(pattern.IsMatch)
            .OrderBy(d => d, caseSensitive ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase)
            .Select(d => d.EnsurePrefix("/")) // paths must appear rooted from here on out
            .ToImmutableArray();

        if (DirectorySearchPatternIncludesRoot(searchPattern))
        {
            matchingDirectories = [.. matchingDirectories.Prepend("/")];
        }

        return matchingDirectories;
    }

    /// <summary>
    /// Whether <see cref="GetMatchingDirectoriesUnder"/> would return <paramref name="directory"/> for the pattern if the
    /// directory existed. Nothing is read from disk, so this also works for a directory that has been deleted.
    /// <paramref name="directory"/> is relative to the repository root, with or without a leading slash.
    /// </summary>
    public static bool MatchesDirectorySearchPattern(string directory, string searchPattern, bool caseSensitive)
    {
        searchPattern = NormalizeDirectorySearchPattern(searchPattern);
        directory = directory.NormalizePathToUnix().Trim('/');
        return directory == string.Empty
            ? DirectorySearchPatternIncludesRoot(searchPattern)
            : GetDirectorySearchRegex(searchPattern, caseSensitive).IsMatch(directory);
    }

    private static string NormalizeDirectorySearchPattern(string searchPattern)
    {
        searchPattern = searchPattern.Replace("\\", "/"); // unix-style paths make things easier
        searchPattern = searchPattern.TrimStart('/'); // pattern shouldn't be rooted
        searchPattern = searchPattern.TrimEnd('/'); // trailing slash is meaningless for directory matching
        return searchPattern == string.Empty
            ? "/" // special case repo root
            : searchPattern;
    }

    // special case some well-known directories that are hard to generate patterns for
    private static bool DirectorySearchPatternIncludesRoot(string normalizedSearchPattern) =>
        normalizedSearchPattern is "/" or "." or "/." or "**/*";

    private static Regex GetDirectorySearchRegex(string searchPattern, bool caseSensitive)
    {
        // translate pattern to regex
        var pb = new StringBuilder();
        pb.Append('^');
        var appendAnchor = true;
        for (int i = 0; i < searchPattern.Length; i++)
        {
            // special case recursive wildcard
            if (searchPattern[i..] == "/**/*")
            {
                pb.Append("($|/.*$)"); // capture just this directory and every subdirectory
                appendAnchor = false;
                break;
            }

            var c = searchPattern[i];
            switch (c)
            {
                case '*':
                    // could be single level or multi-level
                    var isRecursiveMatch = i < searchPattern.Length - 2
                        && searchPattern[i + 1] == '*'
                        && searchPattern[i + 2] == '/';
                    if (isRecursiveMatch)
                    {
                        // match anything
                        pb.Append(".*");
                        i += 2; // consume the extra characters
                    }
                    else
                    {
                        // only match up to a directory separator
                        pb.Append("[^/]*");
                    }
                    break;
                case '?':
                    pb.Append(".");
                    break;
                case '/':
                    pb.Append("/");
                    break;
                default:
                    if ("+()^$.{}[]|\\".Contains(c))
                    {
                        pb.Append('\\');
                    }
                    pb.Append(c);
                    break;
            }
        }

        if (appendAnchor)
        {
            pb.Append('$');
        }

        return new Regex(pb.ToString(), caseSensitive ? RegexOptions.None : RegexOptions.IgnoreCase);
    }
}
