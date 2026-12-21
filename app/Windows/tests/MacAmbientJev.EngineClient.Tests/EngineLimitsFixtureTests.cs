using System;
using System.IO;
using System.Text.Json;
using Xunit;

namespace MacAmbientJev.EngineClient.Tests;

/// <summary>The client's limits equal the values in the shared <c>engine-limits.json</c>, which the Swift tests also read.</summary>
public sealed class EngineLimitsFixtureTests
{
    private static JsonElement Root()
    {
        var path = Path.Combine(AppContext.BaseDirectory, "Fixtures", "engine-limits.json");
        using var document = JsonDocument.Parse(File.ReadAllBytes(path));
        return document.RootElement.Clone();
    }

    private static void AssertMatches(string section, string key, int code)
    {
        var fixture = Root().GetProperty(section).GetProperty(key).GetInt32();
        Assert.True(fixture == code, $"{section}.{key}: engine-limits.json says {fixture}, the code says {code}");
    }

    [Fact]
    public void admissionLimitsEqualTheSharedFixture()
    {
        AssertMatches("admission", "client_ordinary_pending", EngineClientLimits.MaxOrdinaryPending);
        AssertMatches("admission", "client_outgoing_bytes", EngineClientLimits.MaxOutgoingBytes);
        AssertMatches("admission", "engine_reserved_control_requests", EngineClientLimits.ReservedControlPending);
        var admission = Root().GetProperty("admission");
        AssertMatches(
            "admission",
            "client_ordinary_pending",
            EngineClientLimits.Production.OrdinaryPending);
        Assert.True(
            admission.GetProperty("engine_max_admitted_requests").GetInt32() - admission.GetProperty("engine_reserved_control_requests").GetInt32()
                == EngineClientLimits.MaxOrdinaryPending,
            "the client's ordinary pending limit must equal the engine's admitted requests minus its control reserve");
    }

    [Fact]
    public void shellCloseWaitExceedsTheEngineShutdownPause()
    {
        AssertMatches("shutdown", "shell_close_wait_seconds", (int)EngineShellLimits.CloseWait.TotalSeconds);
        var enginePause = Root().GetProperty("shutdown").GetProperty("engine_pause_seconds").GetInt32();
        Assert.True(
            TimeSpan.FromSeconds(enginePause) < EngineShellLimits.CloseWait,
            "the shell's close wait must exceed the engine's shutdown pause");
    }

    [Fact]
    public void dataFolderNameEqualsTheSharedFixture()
    {
        var fixture = Root().GetProperty("windows_data_folder_name").GetString();
        Assert.True(fixture == EngineShellLimits.DataFolderName, $"windows_data_folder_name: engine-limits.json says {fixture}, the code says {EngineShellLimits.DataFolderName}");
    }
}
