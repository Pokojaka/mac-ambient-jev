using MacAmbientJev.EngineClient;
using MacAmbientJev.Presentation;
using MacAmbientJev.Protocol;
using Xunit;

namespace MacAmbientJev.Presentation.Tests;

public sealed partial class ShellStoreTests
{
    [Fact]
    public async Task DeviceResultsAreKeptPerSourceSoAnotherSourceListDoesNotInvalidateTheSelection()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context);
        var capabilities = new EngineCapabilities([EngineSource.Microphone, EngineSource.SystemAudio], 4, EngineUnavailableCapability.None, EngineUnavailableCapability.None);
        var capabilitiesChanged = ChangedAfter(store, state => ReferenceEquals(state.Capabilities, capabilities));
        engine.EmitBatch(new EngineOutput(1, new EngineID(1), null, new EngineEvent.Ready(new EngineReadyPayload(capabilities, State(EngineSetupStatus.Ready, 2)))));
        await capabilitiesChanged; await dispatcher.RunAsync();
        engine.AutoResponse = command =>
        {
            var source = Assert.IsType<EngineCommand.DevicesList>(command).Payload.Source;
            var endpoint = source == EngineSource.Microphone ? new EngineDeviceInfo("mic-endpoint", "Microphone endpoint", false) : new EngineDeviceInfo("system-endpoint", "System endpoint", false);
            return new EngineResult.DevicesList(new EngineDevicesResult(source, [endpoint], null));
        };
        Assert.True(await store.ReloadDevicesAsync(EngineSource.Microphone));
        await RenderAsync(dispatcher, clock);
        live.SelectedDeviceChoice = Assert.Single(live.Devices, choice => choice.Value is EngineDevice.Id);
        Assert.True(live.StartRecording.CanExecute(null));

        Assert.True(await store.ReloadDevicesAsync(EngineSource.SystemAudio));
        await RenderAsync(dispatcher, clock);
        Assert.True(live.StartRecording.CanExecute(null));
        Assert.NotNull(live.SelectedDeviceChoice);
        Assert.Null(live.StartDisabledReason);
    }

    [Theory]
    [InlineData(EngineSetupStatus.SettingsRequired, "設定が必要です")]
    [InlineData(EngineSetupStatus.ModelsRequired, "モデルの準備が必要です")]
    public async Task StartDisabledReasonNamesTheRequiredSetupWhenPreparationIsIdle(EngineSetupStatus setup, string expected)
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context);
        engine.EmitBatch(new EngineOutput(1, new EngineID(2), null, new EngineEvent.State(State(setup, 2))));
        await ChangedTo(store, s => s.Engine?.Setup == setup);
        Assert.False(live.StartRecording.CanExecute(null));
        Assert.Equal(expected, live.StartDisabledReason);
    }

    [Fact]
    public async Task StartDisabledReasonIsNullWhileRecording()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context);
        var recording = State(EngineSetupStatus.Ready, 2) with { Recording = new EngineRecordingState("session", EngineSource.Microphone, new EngineDevice.Default(), EngineRecordingPhase.Recording) };
        engine.EmitBatch(new EngineOutput(1, new EngineID(2), null, new EngineEvent.State(recording)));
        await ChangedTo(store, s => s.Engine?.Recording is not null);
        Assert.False(live.StartRecording.CanExecute(null));
        Assert.Null(live.StartDisabledReason);
    }

    [Fact]
    public async Task FailedInspectionOfASelectedSessionClearsTheSelectionAndShowsTheError()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock); var vm = new SessionsViewModel(context, new TestFolderRevealer());
        var candidate = WithoutTranscript(Readable("opaque-folder", "session", false, false, "一覧"));
        var selection = store.SelectSavedSessionAsync(candidate);
        var request = await engine.NextRequestAsync();
        await ChangedTo(store, s => s.SelectedFolderID == "opaque-folder");
        request.Reject(Failure(EngineErrorCode.Filesystem, "録音フォルダーを読み取れません", EngineRecoveryAction.Retry));
        Assert.False(await selection);
        await RenderAsync(dispatcher, clock);
        Assert.Null(vm.SelectedFolderID); Assert.Null(vm.Inspection);
        Assert.Equal("録音フォルダーを読み取れません", store.State.LastError?.Message);
    }
}
