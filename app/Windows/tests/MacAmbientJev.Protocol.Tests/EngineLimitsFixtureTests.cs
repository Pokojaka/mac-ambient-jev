using System.IO;
using System.Text.Json;
using Xunit;

namespace MacAmbientJev.Protocol.Tests;

/// <summary>The protocol limits equal the values in the shared <c>engine-limits.json</c>, which the Swift tests also read.</summary>
public sealed class EngineLimitsFixtureTests
{
    private static int Limit(string section, string key)
    {
        var path = Path.Combine(System.AppContext.BaseDirectory, "Fixtures", "engine-limits.json");
        using var document = JsonDocument.Parse(File.ReadAllBytes(path));
        return document.RootElement.GetProperty(section).GetProperty(key).GetInt32();
    }

    private static void AssertMatches(string section, string key, int code)
    {
        var fixture = Limit(section, key);
        Assert.True(fixture == code, $"{section}.{key}: engine-limits.json says {fixture}, the code says {code}");
    }

    [Fact]
    public void protocolConstantsEqualTheSharedFixture()
    {
        AssertMatches("threads", "max_threads", EngineProtocolLimits.MaxThreads);
        AssertMatches("paging", "session_list_max_limit", EngineProtocolLimits.SessionListMaxLimit);
        AssertMatches("paging", "transcript_read_max_limit", EngineProtocolLimits.TranscriptReadMaxLimit);
        AssertMatches("paging", "state_queue_max_entries", EngineProtocolLimits.StateQueueMaxEntries);
        AssertMatches("wire", "max_line_bytes", StrictJsonValidator.MaxLineBytes);
        AssertMatches("wire", "max_row_bytes", EngineCodec.MaxRowBytes);
    }

    [Fact]
    public void commandPayloadsAcceptExactlyTheFixtureLimits()
    {
        var sessionList = Limit("paging", "session_list_max_limit");
        new EngineSessionListPayload(null, sessionList).Validate("$");
        Assert.ThrowsAny<System.Exception>(() => new EngineSessionListPayload(null, sessionList + 1).Validate("$"));
        var transcript = Limit("paging", "transcript_read_max_limit");
        new EngineTranscriptReadPayload("s", null, null, transcript).Validate("$");
        Assert.ThrowsAny<System.Exception>(() => new EngineTranscriptReadPayload("s", null, null, transcript + 1).Validate("$"));
    }
}
