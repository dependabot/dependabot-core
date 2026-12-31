using NuGet.Versioning;

using NuGetUpdater.Core.Analyze;

using Xunit;

namespace NuGetUpdater.Core.Test.Analyze;

public class RequirementTests
{
    // Supported OPs (=, !=, >, <, >=, <=, ~>)
    [Theory]
    [InlineData("1.0.0", "1.0.0", true)]
    [InlineData("1.0.0-alpha", "1.0.0", false)]
    [InlineData("1.0.0", "= 1.0.0", true)]
    [InlineData("1.0.0-alpha", "= 1.0.0", false)]
    [InlineData("1.0.0", "!=1.0.1", true)]
    [InlineData("1.0.0", "!= 1.0.0", false)]
    [InlineData("1.0.1", "> 1.0.0", true)]
    [InlineData("1.0.0-alpha", "> 1.0.0", false)]
    [InlineData("1.0.0", "< 1.0.1", true)]
    [InlineData("1.0.0", "<1.0.0-alpha", false)]
    [InlineData("1.0.0", ">= 1.0.0", true)]
    [InlineData("1.0.1", ">= 1.0.0", true)]
    [InlineData("1.0.0-alpha", ">= 1.0.0", false)]
    [InlineData("1.0.0", "<= 1.0.0", true)]
    [InlineData("1.0.0-alpha", "<= 1.0.0", true)]
    [InlineData("1.0.1", "<= 1.0.0", false)]
    [InlineData("1.0.1", "~>1.0.0", true)]
    [InlineData("1.1.0", "~> 1.0.0", false)]
    [InlineData("1.1", "~> 1.0", true)]
    [InlineData("2.0", "~> 1.0", false)]
    [InlineData("1", "~> 1", true)]
    [InlineData("2", "~> 1", false)]
    [InlineData("5.3.8", "< 6, > 5.2.4", true)]
    [InlineData("1.0-preview", ">= 1.x", false)] // wildcards
    [InlineData("1.1-preview", ">= 1.x", true)]
    [InlineData("7.0.0", "7.*", true)] // bare wildcards match the whole prefix
    [InlineData("7.0.1", "7.*", true)]
    [InlineData("7.1.0", "7.*", true)]
    [InlineData("7.1.0-preview", "7.*", true)]
    [InlineData("6.9.9", "7.*", false)]
    [InlineData("8.0.0", "7.*", false)]
    [InlineData("8.0.0-preview", "7.*", false)]
    [InlineData("7.1.0", "7.x", true)]
    [InlineData("7.1.5", "7.1.*", true)]
    [InlineData("7.2.0", "7.1.*", false)]
    [InlineData("0.0.1", "*", true)]
    [InlineData("7.1.0", "= 7.*", true)]
    [InlineData("7.1.0", "!= 7.*", false)]
    [InlineData("8.0.0", "!=7.*", true)]
    [InlineData("7.1.0", "7.*, != 7.0.1", true)]
    [InlineData("7.0.1", "7.*, != 7.0.1", false)]
    public void IsSatisfiedBy(string versionString, string requirementString, bool expected)
    {
        var version = NuGetVersion.Parse(versionString);
        var requirement = Requirement.Parse(requirementString);

        var actual = requirement.IsSatisfiedBy(version);

        Assert.Equal(expected, actual);
    }

    [Theory]
    [InlineData("> *", "> 0")] // standard wildcard, no digits
    [InlineData("> 1.*", "> 1.0")] // standard wildcard, single digit
    [InlineData("> 1.2.*", "> 1.2.0")] // standard wildcard, multiple digit
    [InlineData("> a", "> 0")] // alternate wildcard, no digits
    [InlineData("> 1.a", "> 1.0")] // alternate wildcard, single digit
    [InlineData("> 1.2.a", "> 1.2.0")] // alternate wildcard, multiple digit
    [InlineData(">= 1.40.0, ", ">= 1.40.0")] // empty string following comma
    [InlineData("7.*", "7.*")] // bare wildcards keep their original text
    [InlineData(" = 7.x ", "7.x")]
    [InlineData("!=7.1.*", "!= 7.1.*")]
    [InlineData("7.*, != 7.0.1", "7.*, != 7.0.1")]
    public void Parse_Requirement(string givenRequirementString, string expectedRequirementString)
    {
        var parsedRequirement = Requirement.Parse(givenRequirementString);
        var actualRequirementString = parsedRequirement.ToString();
        Assert.Equal(expectedRequirementString, actualRequirementString);
    }

    [Theory]
    [InlineData("> = 1.0.0")] // Invalid format
    [InlineData("<>= 1.0.0")] // Invalid Operator
    [InlineData(">")] // Missing version
    [InlineData("99999999999.*")] // Wildcard prefix overflows
    public void Parse_ThrowsForInvalid(string requirementString)
    {
        Assert.Throws<ArgumentException>(() => Requirement.Parse(requirementString));
    }

    [Theory]
    [InlineData("1.0.0-alpha", "1.1.0.0")]
    [InlineData("1.0.0.0", "1.0.1.0")]
    [InlineData("1.0.0", "1.1.0.0")]
    [InlineData("1.0", "2.0.0.0")]
    [InlineData("1", "2.0.0.0")]
    public void Bump(string versionString, string expectedString)
    {
        var version = NuGetVersion.Parse(versionString);
        var expected = Version.Parse(expectedString);

        var actual = Requirement.Bump(version);

        Assert.Equal(expected, actual);
    }
}
