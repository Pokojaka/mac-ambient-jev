using MacAmbientJev.EngineClient;
using MacAmbientJev.Presentation;
using MacAmbientJev.Protocol;
using Xunit;

namespace MacAmbientJev.Presentation.Tests;

public sealed partial class ShellStoreTests
{
    [Fact]
    public async Task EditingTheDraftClearsAFailedSettingsReplaceError()
    {
        var old = Settings(2, false, false, false, null); var draft = Settings(3, true, true, false, "/draft");
        var engine = new Fake(State(EngineSetupStatus.Ready, 2), Response(SettingsResult(7, old)));
        await using var store = await Start(engine);
        await store.SetSettingsDraftAsync(draft);
        var commit = store.CommitSettingsAsync(); var request = await engine.NextRequestAsync();
        request.Reject(Failure(EngineErrorCode.InvalidSettings, "settings rejected", EngineRecoveryAction.Retry));
        Assert.False(await commit); Assert.Equal(EngineErrorCode.InvalidSettings, store.State.LastError!.Code);
        await store.SetSettingsDraftAsync(Settings(3, true, true, false, "/edited"));
        Assert.Null(store.State.LastError);
    }

    [Fact]
    public async Task EditingTheDraftKeepsAnEngineErrorFromAnotherCommand()
    {
        var old = Settings(2, false, false, false, null);
        var engine = new Fake(State(EngineSetupStatus.Ready, 2), Response(SettingsResult(7, old)));
        await using var store = await Start(engine);
        var start = store.ExecuteAsync(new EngineCommand.RecordingStart(new EngineRecordingStartPayload(EngineSource.Microphone, new EngineDevice.Default())));
        var request = await engine.NextRequestAsync();
        request.Reject(Failure(EngineErrorCode.Busy, "busy", EngineRecoveryAction.Retry));
        Assert.False(await start);
        await store.SetSettingsDraftAsync(Settings(3, true, true, false, "/edited"));
        Assert.Equal(EngineErrorCode.Busy, store.State.LastError!.Code);
    }
}
