using System.Collections.Specialized;
using System.ComponentModel;
using MacAmbientJev.EngineClient;
using MacAmbientJev.Presentation;
using MacAmbientJev.Protocol;
using Xunit;

namespace MacAmbientJev.Presentation.Tests;

public sealed partial class ShellStoreTests
{
    [Fact]
    public async Task RecordingStaysAvailableWhileModelsArePrepared()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context); var settings = new SettingsViewModel(context);
        Assert.True(settings.PrepareModels.CanExecute(null));
        var pending = store.ExecuteAsync(new EngineCommand.ModelsPrepare(new EngineEmptyPayload())); var request = await engine.NextRequestAsync();
        await ChangedTo(store, s => s.IsPending(EngineCommandName.ModelsPrepare));
        Assert.True(live.StartRecording.CanExecute(null)); Assert.False(settings.PrepareModels.CanExecute(null));
        request.Reject(Failure(EngineErrorCode.Busy, "busy", EngineRecoveryAction.Retry)); Assert.False(await pending);
        var preparing = State(EngineSetupStatus.Ready, 2) with { Presentation = new EnginePresentationState("待機中", null, EngineRecordingTone.Neutral, EnginePreparationPhase.Preparing, "モデルを準備しています", null, null, [], false, null, 0, null, EngineProcessingIndicator.Idle) };
        engine.EmitBatch(new EngineOutput(1, new EngineID(2), null, new EngineEvent.State(preparing)));
        await ChangedTo(store, s => s.Engine?.Presentation.PreparationPhase == EnginePreparationPhase.Preparing);
        Assert.True(live.StartRecording.CanExecute(null)); Assert.False(settings.PrepareModels.CanExecute(null));
    }
    [Fact]
    public async Task SettingsPreparationStatusIsWaitingWhileModelsAreNotLoaded()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var settings = new SettingsViewModel(context);
        Assert.Equal(EnginePreparationPhase.Idle, store.State.Engine!.Presentation.PreparationPhase);
        Assert.Equal("状態: 待機中", settings.PreparationStatus);
    }
    [Theory]
    [InlineData(EnginePreparationPhase.Ready, null, "状態: 準備済み")]
    [InlineData(EnginePreparationPhase.Preparing, "モデルを準備しています", "状態: モデルを準備しています")]
    [InlineData(EnginePreparationPhase.Failed, "モデルを準備できませんでした", "状態: モデルを準備できませんでした")]
    public async Task SettingsPreparationStatusFollowsPreparationPhase(EnginePreparationPhase phase, string? statusText, string expected)
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var settings = new SettingsViewModel(context);
        var state = State(EngineSetupStatus.Ready, 2);
        state = state with { Presentation = state.Presentation with { PreparationPhase = phase, PreparationStatusText = statusText } };
        engine.EmitBatch(new EngineOutput(1, new EngineID(2), null, new EngineEvent.State(state)));
        await ChangedTo(store, s => s.Engine?.Presentation.PreparationPhase == phase);
        await dispatcher.RunAsync();
        Assert.Equal(expected, settings.PreparationStatus);
    }
    [Fact]
    public async Task StartRecordingIsDisabledWhileAudioImportIsPending()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context);
        Assert.True(live.StartRecording.CanExecute(null));

        var importing = store.ImportAudioAsync(@"C:\audio\long-recording.wav");
        var request = await engine.NextRequestAsync();
        Assert.IsType<EngineCommand.SessionImport>(request.Command);
        await ChangedTo(store, state => state.IsPending(EngineCommandName.SessionImport));
        var canStartDuringImport = live.StartRecording.CanExecute(null);
        var disabledReasonDuringImport = live.StartDisabledReason;
        request.Complete(new EngineResult.SessionImport(new EngineSessionPayload("imported-session")));
        Assert.True(await importing);

        Assert.False(canStartDuringImport, "Start is enabled while the engine is still importing audio.");
        Assert.Equal("音声ファイルを読み込んでいるため録音を開始できません", disabledReasonDuringImport);
    }

    [Fact]
    public async Task EngineFailureHidesStaleLiveStatusAndProcessingBadge()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context); var idle = store.State.Engine!;
        var processing = idle with
        {
            Revision = new EngineID(2), Screen = EngineScreen.Processing, Recovery = EngineRecoveryStatus.Running,
            Queue = [new EngineQueuedOperation("processing-session", EngineStage.Processing)],
            Presentation = idle.Presentation with
            {
                RecordingStatusText = "録音中", RecordingStartDisabledReason = "残りを処理している間は録音を開始できません",
                PreparationPhase = EnginePreparationPhase.Preparing, PreparationStatusText = "準備中",
                RecoveryStatusText = "復旧中", ProcessingStatusText = "処理中"
            }
        };
        EmitSessionState(engine, processing);
        await ChangedTo(store, state => state.Engine?.Revision == processing.Revision); await RenderAsync(dispatcher, clock);
        Assert.Contains(live.StatusItems, item => item.Text == "録音中"); Assert.Contains(live.StatusItems, item => item.Text == "準備中");
        Assert.Contains(live.StatusItems, item => item.Text == "復旧中"); Assert.Contains(live.StatusItems, item => item.Text == "処理中");
        Assert.Equal("残りを処理中", live.BadgeText);

        var failure = new EngineClientFailure("process exited", 7, null, new StderrSnapshot([], 0));
        engine.SignalFailure(failure); engine.CompleteFailure(failure);
        var failed = await ChangedTo(store, state => state.Phase == ShellPhase.EngineFailed); await RenderAsync(dispatcher, clock);
        Assert.Same(processing, failed.Engine); Assert.Empty(live.StatusItems); Assert.Null(live.BadgeText);
        Assert.Equal("文字起こしエンジンが停止しました。アプリを終了して起動し直してください。", live.StartDisabledReason);
    }

    [Fact]
    public async Task EngineFailureResetsRecordingToggleAndExplainsDisabledImport()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context);
        EmitSessionState(engine, store.State.Engine! with
        {
            Revision = new EngineID(2), Screen = EngineScreen.Live,
            Recording = new EngineRecordingState("live-session", EngineSource.Microphone, new EngineDevice.Default(), EngineRecordingPhase.Recording)
        });
        await ChangedTo(store, state => state.Engine?.Recording?.SessionID == "live-session"); await RenderAsync(dispatcher, clock);
        Assert.True(live.IsRecordingToggleStop); Assert.Equal("録音を停止", live.RecordingToggleLabel);

        var failure = new EngineClientFailure("process exited", 7, null, new StderrSnapshot([], 0));
        engine.SignalFailure(failure); engine.CompleteFailure(failure);
        await ChangedTo(store, state => state.Phase == ShellPhase.EngineFailed); await RenderAsync(dispatcher, clock);
        Assert.Equal("録音を開始", live.RecordingToggleLabel); Assert.False(live.IsRecordingToggleStop);
        Assert.Equal("文字起こしエンジンが停止しました。アプリを終了して起動し直してください。", live.ImportDisabledReason);
    }

    [Fact]
    public async Task StartRecordingIsDisabledWhileStoppedRecordingIsProcessing()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context);
        Assert.True(live.StartRecording.CanExecute(null));

        // After Stop has replied, the recording is gone but its processing is running.
        var idle = store.State.Engine!;
        var processing = idle with
        {
            Revision = new EngineID(2),
            Screen = EngineScreen.Processing,
            Queue = [new EngineQueuedOperation("stopped-session", EngineStage.Processing)],
            Presentation = idle.Presentation with { ProcessingIndicator = EngineProcessingIndicator.Running, RecordingStartDisabledReason = "残りを処理している間は録音を開始できません" }
        };
        EmitSessionState(engine, processing);
        await ChangedTo(store, state => state.Engine?.Revision == processing.Revision);

        Assert.False(live.StartRecording.CanExecute(null), "Start is enabled while the engine is processing the stopped recording.");
        Assert.Equal("残りを処理している間は録音を開始できません", live.StartDisabledReason);
        var modelHeld = processing with { Revision = new EngineID(3), Recovery = EngineRecoveryStatus.Running, Presentation = processing.Presentation with { ProcessingIndicator = EngineProcessingIndicator.Idle, RecordingStartDisabledReason = null } };
        EmitSessionState(engine, modelHeld);
        await ChangedTo(store, state => state.Engine?.Revision == modelHeld.Revision);
        Assert.True(live.StartRecording.CanExecute(null));
    }

    [Fact]
    public async Task CanExecuteTracksPendingAndPhase()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context); var diagnostics = new DiagnosticsViewModel(context);
        var payload = new EngineRecordingStartPayload(EngineSource.Microphone, new EngineDevice.Default());
        Assert.True(live.StartRecording.CanExecute(null)); live.StartRecording.Execute(null); live.StartRecording.Execute(null);
        Assert.False(live.StartRecording.CanExecute(null)); var execution = live.StartRecording.Execution!; var request = await engine.NextRequestAsync();
        await ChangedTo(store, s => s.IsPending(EngineCommandName.RecordingStart));
        Assert.False(live.StartRecording.CanExecute(null)); Assert.Equal(2, engine.SentCount);
        request.Reject(Failure(EngineErrorCode.Busy, "busy", EngineRecoveryAction.Retry)); await execution;
        var direct = store.ExecuteAsync(new EngineCommand.RecordingStart(payload)); request = await engine.NextRequestAsync();
        await ChangedTo(store, s => s.IsPending(EngineCommandName.RecordingStart)); Assert.False(live.StartRecording.CanExecute(null));
        request.Reject(Failure(EngineErrorCode.Busy, "busy", EngineRecoveryAction.Retry)); Assert.False(await direct);
        var revision = 1UL;
        foreach (var phase in Enum.GetValues<EngineRecordingPhase>())
        {
            var state = State(EngineSetupStatus.Ready, ++revision) with { Recording = new EngineRecordingState("session", EngineSource.Microphone, new EngineDevice.Default(), phase) };
            engine.EmitBatch(new EngineOutput(1, new EngineID(revision), null, new EngineEvent.State(state)));
            await ChangedTo(store, s => s.Engine?.Revision == new EngineID(revision));
            Assert.False(live.StartRecording.CanExecute(null));
            Assert.Equal(phase is EngineRecordingPhase.Recording or EngineRecordingPhase.WaitingForDevice, live.StopRecording.CanExecute(null));
        }
        var failed = new EngineClientFailure("exited", 1, Failure(EngineErrorCode.DeviceFailure, "failed", EngineRecoveryAction.Retry), new StderrSnapshot([], 0));
        engine.SignalFailure(failed); engine.CompleteFailure(failed); await ChangedTo(store, s => s.Phase == ShellPhase.EngineFailed);
        Assert.False(live.StartRecording.CanExecute(null)); Assert.False(diagnostics.Refresh.CanExecute(null));
    }
    [Fact]
    public async Task RecordingSelectionAtLaunchUsesCachedChoiceInstances()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context);
        var sources = live.Sources; var devices = live.Devices;
        Assert.Same(Assert.Single(sources), live.SelectedSourceChoice);
        Assert.Same(Assert.Single(devices), live.SelectedDeviceChoice);
        Assert.Equal(EngineSource.Microphone, live.SelectedSourceChoice!.Value);
        Assert.Equal(new EngineDevice.Default(), live.SelectedDeviceChoice!.Value);
        live.SelectedSourceChoice = null; live.SelectedDeviceChoice = null;
        Assert.Same(sources, live.Sources); Assert.Same(devices, live.Devices);
        Assert.Same(sources[0], live.SelectedSourceChoice); Assert.Same(devices[0], live.SelectedDeviceChoice);
        Assert.True(live.StartRecording.CanExecute(null));
    }

    [Fact]
    public async Task RecordingSelectionUsesCurrentSourceAndDeviceDraft()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context);
        Assert.Equal(EngineSource.Microphone, live.SelectedSource);
        Assert.Equal(new EngineDevice.Default(), live.SelectedDevice);
        Assert.Equal("既定のデバイス", Assert.Single(live.Devices).Label);
        var initialSources = live.Sources;

        var capabilities = new EngineCapabilities([EngineSource.Microphone, EngineSource.SystemAudio],
            4, EngineUnavailableCapability.None, EngineUnavailableCapability.None);
        var capabilitiesChanged = ChangedAfter(store, state => ReferenceEquals(state.Capabilities, capabilities));
        engine.EmitBatch(new EngineOutput(1, new EngineID(1), null,
            new EngineEvent.Ready(new EngineReadyPayload(capabilities, State(EngineSetupStatus.Ready, 2)))));
        await capabilitiesChanged; await dispatcher.RunAsync();
        live.SelectedSourceChoice = null;
        var sourceChoices = live.Sources;
        Assert.NotSame(initialSources, sourceChoices);
        Assert.NotSame(initialSources[0], live.SelectedSourceChoice);
        Assert.Same(sourceChoices[0], live.SelectedSourceChoice);
        Assert.Equal(new[] { EngineSource.Microphone, EngineSource.SystemAudio }, sourceChoices.Select(choice => choice.Value));
        Assert.Equal(new[] { "マイク", "システム音声" }, sourceChoices.Select(choice => choice.Label));

        var requestedSources = new List<EngineSource>();
        EngineResult DevicesResponse(EngineCommand command)
        {
            var request = Assert.IsType<EngineCommand.DevicesList>(command);
            var source = request.Payload.Source; requestedSources.Add(source);
            var endpoint = source switch
            {
                EngineSource.Microphone => new EngineDeviceInfo("mic-endpoint", "Microphone endpoint", false),
                EngineSource.SystemAudio => new EngineDeviceInfo("system-endpoint", "System endpoint", false),
                _ => throw new InvalidOperationException($"Unexpected source {source}.")
            };
            return new EngineResult.DevicesList(new EngineDevicesResult(source, [endpoint], null));
        }
        engine.AutoResponse = DevicesResponse;
        Assert.True(live.RefreshDevices.CanExecute(null));
        live.RefreshDevices.Execute(null); await live.RefreshDevices.Execution!;
        await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(100)); await dispatcher.RunAsync();
        Assert.Equal(new[] { EngineSource.Microphone }, requestedSources);
        var microphoneChoices = live.Devices;
        var microphoneChoice = Assert.Single(microphoneChoices, choice => choice.Value is EngineDevice.Id);
        Assert.Equal("Microphone endpoint", microphoneChoice.Label);
        Assert.Same(sourceChoices, live.Sources);

        engine.AutoResponse = null;
        live.SelectedDeviceChoice = microphoneChoice;
        Assert.True(live.StartRecording.CanExecute(null));
        live.StartRecording.Execute(null);
        var startExecution = live.StartRecording.Execution!; var startRequest = await engine.NextRequestAsync();
        await ChangedTo(store, state => state.IsPending(EngineCommandName.RecordingStart));
        Assert.False(live.CanChangeRecordingSelection);
        Assert.Equal(new EngineRecordingStartPayload(EngineSource.Microphone, new EngineDevice.Id("mic-endpoint")),
            Assert.IsType<EngineCommand.RecordingStart>(startRequest.Command).Payload);
        startRequest.Reject(Failure(EngineErrorCode.Busy, "busy", EngineRecoveryAction.Retry)); await startExecution;
        await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(100)); await dispatcher.RunAsync();
        Assert.Same(sourceChoices, live.Sources); Assert.Same(microphoneChoices, live.Devices);

        live.SelectedDeviceChoice = null;
        Assert.Same(microphoneChoice, live.SelectedDeviceChoice);
        Assert.True(live.StartRecording.CanExecute(null));
        engine.AutoResponse = DevicesResponse;
        var systemDevicesPending = ChangedAfter(store, state => state.IsPending(EngineCommandName.DevicesList));
        live.SelectedSourceChoice = Assert.Single(sourceChoices, choice => choice.Value == EngineSource.SystemAudio);
        Assert.Equal(new EngineDevice.Default(), live.SelectedDevice);
        Assert.Same(Assert.Single(live.Devices), live.SelectedDeviceChoice);
        Assert.Equal("既定のデバイス", live.SelectedDeviceChoice!.Label);
        await systemDevicesPending;
        await live.RefreshDevices.Execution!;
        await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(100)); await dispatcher.RunAsync();
        engine.AutoResponse = null;
        Assert.Equal(new[] { EngineSource.Microphone, EngineSource.SystemAudio }, requestedSources);
        Assert.DoesNotContain(live.Devices, choice => choice.Value is EngineDevice.Id id && id.ID == "mic-endpoint");
        Assert.Contains(live.Devices, choice => choice.Value is EngineDevice.Id id && id.ID == "system-endpoint");
        Assert.Same(live.Devices[0], live.SelectedDeviceChoice);
        live.SelectedSourceChoice = null; live.SelectedDeviceChoice = null;
        Assert.Same(sourceChoices[1], live.SelectedSourceChoice);
        Assert.Same(live.Devices[0], live.SelectedDeviceChoice);
        Assert.True(live.StartRecording.CanExecute(null));
        live.StartRecording.Execute(null);
        startExecution = live.StartRecording.Execution!; startRequest = await engine.NextRequestAsync();
        Assert.Equal(new EngineRecordingStartPayload(EngineSource.SystemAudio, new EngineDevice.Default()),
            Assert.IsType<EngineCommand.RecordingStart>(startRequest.Command).Payload);
        startRequest.Reject(Failure(EngineErrorCode.Busy, "busy", EngineRecoveryAction.Retry)); await startExecution;

        live.SelectedDeviceChoice = microphoneChoice;
        Assert.Equal(new EngineDevice.Id("mic-endpoint"), live.SelectedDevice);
        Assert.Null(live.SelectedDeviceChoice);
        Assert.False(live.StartRecording.CanExecute(null));
        Assert.Equal("選択したデバイスは利用できません", live.StartDisabledReason);
        live.SelectedDeviceChoice = null;
        Assert.Equal(new EngineDevice.Id("mic-endpoint"), live.SelectedDevice);
        Assert.False(live.StartRecording.CanExecute(null));
        live.SelectedSourceChoice = new ShellSourceChoice((EngineSource)999, "Invalid source");
        Assert.Null(live.SelectedSourceChoice);
        Assert.False(live.StartRecording.CanExecute(null));
        Assert.False(live.RefreshDevices.CanExecute(null));
    }

    [Fact]
    public async Task RefreshedDeviceChoicesPreserveSelectionIdentityWithoutDefaultingMissingDevices()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context);
        async Task Refresh(EngineDeviceInfo[] endpoints)
        {
            engine.AutoResponse = command =>
            {
                Assert.IsType<EngineCommand.DevicesList>(command);
                return new EngineResult.DevicesList(new EngineDevicesResult(EngineSource.Microphone, endpoints, null));
            };
            live.RefreshDevices.Execute(null); await live.RefreshDevices.Execution!;
            await RenderAsync(dispatcher, clock);
        }

        await Refresh([new EngineDeviceInfo("mic", "Original name", false)]);
        var originalChoices = live.Devices;
        var original = Assert.Single(originalChoices, choice => choice.Value is EngineDevice.Id);
        live.SelectedDeviceChoice = original;
        Assert.Same(original, live.SelectedDeviceChoice);
        await Refresh([new EngineDeviceInfo("mic", "Updated name", false)]);
        // ItemsSource replacement can clear SelectedItem before the new selection is read.
        live.SelectedDeviceChoice = null;
        var refreshedChoices = live.Devices;
        var refreshed = Assert.Single(refreshedChoices, choice => choice.Value is EngineDevice.Id);
        Assert.NotSame(originalChoices, refreshedChoices); Assert.NotSame(original, refreshed);
        Assert.Equal("Updated name", refreshed.Label);
        Assert.Same(refreshed, live.SelectedDeviceChoice);
        Assert.Equal(new EngineDevice.Id("mic"), live.SelectedDevice);
        Assert.True(live.StartRecording.CanExecute(null));
        live.SelectedDeviceChoice = original;
        Assert.Same(refreshed, live.SelectedDeviceChoice);

        await Refresh([]);
        live.SelectedDeviceChoice = null;
        Assert.Equal(new EngineDevice.Default(), Assert.Single(live.Devices).Value);
        Assert.Equal(new EngineDevice.Id("mic"), live.SelectedDevice);
        Assert.Null(live.SelectedDeviceChoice);
        Assert.False(live.StartRecording.CanExecute(null));
        Assert.Equal("選択したデバイスは利用できません", live.StartDisabledReason);
        live.SelectedDeviceChoice = new ShellDeviceChoice(new EngineDevice.Id("unknown"), "Unknown device");
        Assert.Equal(new EngineDevice.Id("unknown"), live.SelectedDevice);
        Assert.Null(live.SelectedDeviceChoice); Assert.False(live.StartRecording.CanExecute(null));

        live.SelectedDeviceChoice = Assert.Single(live.Devices);
        Assert.Same(live.Devices[0], live.SelectedDeviceChoice);
        Assert.True(live.StartRecording.CanExecute(null));
    }

    [Fact]
    public async Task RenderWaitsForFirstDispatcherPostAfterStatePublication()
    {
        var engine = NewEngine(); var storeClock = new ManualClock(); await using var store = await Start(engine, storeClock);
        var targetRevision = new EngineID(2); var statePublished = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseUiContext = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        store.Changed += (_, _) =>
        {
            if (store.State.Engine?.Revision == targetRevision && statePublished.TrySetResult())
                releaseUiContext.Task.GetAwaiter().GetResult();
        };
        var clock = new ManualClock(); var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context); var processing = store.State.Engine! with { Revision = targetRevision, Screen = EngineScreen.Processing };
        Task? renderTask = null;
        try
        {
            EmitSessionState(engine, processing);
            await statePublished.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            await ChangedTo(store, state => state.Engine?.Revision == targetRevision);
            Assert.Equal(0, dispatcher.PendingCount);
            renderTask = RenderAsync(dispatcher, clock);
        }
        finally { releaseUiContext.TrySetResult(); }
        await renderTask!.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.Equal("残りを処理中", live.BadgeText);
    }

    [Fact]
    public async Task OneDispatcherRefreshPerBatch()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context); var queue = new ProcessingQueueViewModel(context); var sessions = new SessionsViewModel(context, new TestFolderRevealer());
        var settings = new SettingsViewModel(context); var diagnostics = new DiagnosticsViewModel(context);
        var notifications = 0; var commandNotifications = 0;
        void PropertyChanged(object? sender, PropertyChangedEventArgs args) { Assert.True(dispatcher.IsRunningCallback); Interlocked.Increment(ref notifications); }
        foreach (var vm in new ScreenViewModel[] { live, queue, sessions, settings, diagnostics }) vm.PropertyChanged += PropertyChanged;
        foreach (var command in new[] { live.StartRecording, sessions.List, settings.Commit, diagnostics.Refresh })
            command.CanExecuteChanged += (_, _) => { Assert.True(dispatcher.IsRunningCallback); Interlocked.Increment(ref commandNotifications); };
        var first = new EngineProgressPayload(EngineStage.ValidatingModels, 1, 9, null);
        var incoming = State(EngineSetupStatus.Ready, 2) with { Presentation = State(EngineSetupStatus.Ready, 2).Presentation with { RecordingStatusText = "changed" } };
        var firstChanged = ChangedAfter(store, s => s.Progress == first);
        engine.EmitBatch(new EngineOutput(1, new EngineID(1), null, new EngineEvent.State(incoming)), new EngineOutput(1, new EngineID(2), null, new EngineEvent.Progress(first)), Rows("irrelevant", EngineRowsKind.Changes));
        await ChangedTo(store, s => s.Progress == first); await firstChanged; Assert.Equal(1, dispatcher.PendingCount);
        Assert.Equal("Idle", live.Presentation?.RecordingStatusText); Assert.Null(queue.Progress); Assert.Null(diagnostics.Diagnostics);
        Assert.Equal(store.State.SettingsDraft, settings.Draft); Assert.Equal(0, notifications); Assert.Equal(0, commandNotifications);
        await dispatcher.RunAsync(); Assert.Equal(5, notifications); Assert.True(commandNotifications > 0); Assert.Equal("changed", live.Presentation?.RecordingStatusText); Assert.Equal(first, queue.Progress);
        var second = new EngineProgressPayload(EngineStage.LoadingModels, 3, 9, null);
        var delayChanged = ChangedAfter(store, s => s.Progress?.CompletedUnits == 2);
        engine.EmitBatch(new EngineOutput(1, new EngineID(3), null, new EngineEvent.Progress(new EngineProgressPayload(EngineStage.LoadingModels, 2, 9, null)))); await delayChanged;
        await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(100));
        var latestChanged = ChangedAfter(store, s => s.Progress == second); engine.EmitBatch(new EngineOutput(1, new EngineID(4), null, new EngineEvent.Progress(second)));
        await ChangedTo(store, s => s.Progress == second); await latestChanged; Assert.Equal(1, dispatcher.PendingCount); Assert.Equal(1, dispatcher.MaximumPending);
        await dispatcher.RunAsync(); Assert.Equal(second, queue.Progress);
        var nested = new EngineProgressPayload(EngineStage.LoadingModels, 4, 9, null); Task<ShellState>? nestedChange = null;
        live.PropertyChanged += (_, _) => { if (dispatcher.IsRunningCallback && nestedChange is null) { nestedChange = ChangedAfter(store, s => s.Progress == nested); engine.EmitBatch(new EngineOutput(1, new EngineID(5), null, new EngineEvent.Progress(nested))); } };
        var third = new EngineProgressPayload(EngineStage.LoadingModels, 5, 9, null); var thirdChanged = ChangedAfter(store, s => s.Progress == third);
        engine.EmitBatch(new EngineOutput(1, new EngineID(6), null, new EngineEvent.Progress(third)));
        await ChangedTo(store, s => s.Progress == third); await thirdChanged; await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(100)); Assert.Equal(1, dispatcher.PendingCount); await dispatcher.RunAsync(); await ChangedTo(store, s => s.Progress == nested); await nestedChange!;
        await clock.WaitForTimerAsync(); Assert.Equal(0, dispatcher.PendingCount); clock.Advance(TimeSpan.FromMilliseconds(100)); Assert.Equal(1, dispatcher.PendingCount); await dispatcher.RunAsync();
        Assert.Equal(nested, queue.Progress); Assert.Equal(1, dispatcher.MaximumPending);
    }
    [Fact]
    public async Task NoticesSeparateOrderedMessagesFromDiagnostics()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context); var current = store.State.Engine!;
        var presentation = current.Presentation with
        {
            SilenceWarningActive = true, SilenceWarningText = "無音が検出されました",
            AudioGapCount = 1, AudioGapText = "音声が途切れました",
            LiveFailureNotices = ["録音を継続できませんでした"],
            PreparationPhase = EnginePreparationPhase.Failed, PreparationStatusText = "モデルを読み込めませんでした"
        };
        var stateChanged = ChangedAfter(store, state => state.Engine?.Revision == new EngineID(2));
        engine.EmitBatch(new EngineOutput(1, new EngineID(1), null,
            new EngineEvent.State(current with { Revision = new EngineID(2), Presentation = presentation })));
        await stateChanged;
        await dispatcher.RunAsync();

        var failure = new EngineClientFailure("engine process exited", 7, null,
            new StderrSnapshot(System.Text.Encoding.UTF8.GetBytes("readable stderr diagnostic"), 17));
        engine.SignalFailure(failure); engine.CompleteFailure(failure);
        await ChangedTo(store, state => state.EngineFailure?.ExitCode == 7);
        await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(100)); await dispatcher.RunAsync();
        var message = string.Join(Environment.NewLine, "文字起こしエンジンが停止しました", "アプリを終了して起動し直してください");
        var details = string.Join(Environment.NewLine, "内部メッセージ: engine process exited", "終了コード: 7", "標準エラー出力: readable stderr diagnostic", "標準エラー出力の破棄バイト数: 17");
        var notices = live.Notices;
        Assert.Equal(new[]
        {
            new ShellNotice(ShellNoticeSeverity.Warning, "無音が検出されました", null),
            new ShellNotice(ShellNoticeSeverity.Warning, "音声が途切れました", null),
            new ShellNotice(ShellNoticeSeverity.Error, "録音を継続できませんでした", null),
            new ShellNotice(ShellNoticeSeverity.Error, "モデルを読み込めませんでした", null),
            new ShellNotice(ShellNoticeSeverity.Error, message, details)
        }, notices);
    }

    [Fact]
    public async Task StatusItemsKeepFirstToneForDuplicateText()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context); var current = store.State.Engine!;
        var presentation = current.Presentation with
        {
            RecordingStatusText = "音声認識モデルを読み込み中（25%）",
            PreparationPhase = EnginePreparationPhase.Preparing,
            PreparationStatusText = "音声認識モデルを読み込み中（25%）",
            RecordingTone = EngineRecordingTone.Neutral
        };
        var stateChanged = ChangedAfter(store, state => state.Engine?.Revision == new EngineID(2));
        engine.EmitBatch(new EngineOutput(1, new EngineID(1), null,
            new EngineEvent.State(current with { Revision = new EngineID(2), Presentation = presentation })));
        await stateChanged;
        await dispatcher.RunAsync();
        Assert.Equal(new ShellStatusItem(ShellStatusTone.Neutral, "音声認識モデルを読み込み中（25%）"), Assert.Single(live.StatusItems));
    }

    [Theory]
    [InlineData(EngineSeverity.Warning, ShellNoticeSeverity.Warning)]
    [InlineData(EngineSeverity.Fatal, ShellNoticeSeverity.Error)]
    public async Task UnsolicitedErrorNoticeUsesSeverityAndSuppressesMatchingStatus(EngineSeverity severity, ShellNoticeSeverity noticeSeverity)
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        const string commandError = "コマンドの実行に失敗しました";
        await store.ReportCommandErrorAsync(commandError);
        var failure = Failure(EngineErrorCode.DeviceFailure, "デバイスに接続できませんでした", EngineRecoveryAction.Retry) with { Severity = severity };
        var current = store.State.Engine!;
        var failedState = current with
        {
            Revision = new EngineID(2),
            Presentation = current.Presentation with { RecordingStatusText = failure.Message, RecordingTone = EngineRecordingTone.Error }
        };
        engine.EmitBatch(new EngineOutput(1, new EngineID(1), null, new EngineEvent.State(failedState)),
            new EngineOutput(1, new EngineID(2), null, new EngineEvent.Error(failure)));
        await ChangedTo(store, state => state.Engine?.Revision == new EngineID(2) && state.LastError == failure);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context);
        Assert.Equal(new[] { new ShellNotice(noticeSeverity, failure.Message, null), new ShellNotice(ShellNoticeSeverity.Error, commandError, null) }, live.Notices);
        Assert.DoesNotContain(live.StatusItems, item => item.Text == failure.Message);
    }

    [Fact]
    public async Task ToggleRecordingStartsAndStopsThroughBoundCommand()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context);
        Assert.Equal("録音を開始", live.RecordingToggleLabel); Assert.False(live.IsRecordingToggleStop);
        Assert.True(live.ToggleRecording.CanExecute(null)); live.ToggleRecording.Execute(null);
        var startExecution = live.ToggleRecording.Execution!; var start = await engine.NextRequestAsync();
        Assert.IsType<EngineCommand.RecordingStart>(start.Command);
        start.Complete(new EngineResult.RecordingStart(new EngineSessionPayload("toggle-session")));
        await startExecution;
        var watch = await engine.NextRequestAsync();
        var tailChanged = ChangedAfter(store, state => state.Transcript.Tail?.Revision == new EngineID(1));
        watch.Complete(new EngineResult.TranscriptWatch(new EngineTranscriptPage("toggle-session", new EngineID(1), [], null, null)));
        await tailChanged;
        await dispatcher.RunAsync();

        var recording = State(EngineSetupStatus.Ready, 2) with
        {
            Recording = new EngineRecordingState("toggle-session", EngineSource.Microphone, new EngineDevice.Default(), EngineRecordingPhase.Recording)
        };
        engine.EmitBatch(new EngineOutput(1, new EngineID(2), null, new EngineEvent.State(recording)));
        await ChangedTo(store, state => state.Engine?.Recording?.SessionID == "toggle-session");
        await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(100)); await dispatcher.RunAsync();
        Assert.True(live.IsRecordingToggleStop); Assert.Equal("録音を停止", live.RecordingToggleLabel);
        Assert.True(live.ToggleRecording.CanExecute(null)); live.ToggleRecording.Execute(null);
        var stopExecution = live.ToggleRecording.Execution!; var stop = await engine.NextRequestAsync();
        var stopCommand = Assert.IsType<EngineCommand.RecordingStop>(stop.Command);
        Assert.Equal(new EngineSessionPayload("toggle-session"), stopCommand.Payload);
        stop.Complete(new EngineResult.RecordingStop(new EngineSessionPayload("toggle-session")));
        await stopExecution;
    }

    [Fact]
    public async Task DispatcherRejectionFailsStore()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher { Reject = true }; using var context = new ShellUiContext(store, dispatcher, clock);
        var diagnostics = new DiagnosticsViewModel(context); var notifications = 0;
        diagnostics.PropertyChanged += (_, _) => notifications++;
        var progress = new EngineProgressPayload(EngineStage.ValidatingModels, 1, 2, null);
        engine.EmitBatch(new EngineOutput(1, new EngineID(1), null, new EngineEvent.Progress(progress)));
        var failed = await ChangedTo(store, s => s.StoreFailure is not null && s.Phase == ShellPhase.EngineFailed);
        Assert.Equal("UI dispatcher rejected the refresh.", failed.StoreFailure);
        Assert.Contains("InvalidOperationException: UI dispatcher rejected the refresh.", failed.StoreFailureDetails);
        Assert.Equal(0, notifications);
        engine.EmitBatch(new EngineOutput(1, new EngineID(2), null, new EngineEvent.Progress(progress with { CompletedUnits = 2 })));
        await ChangedTo(store, s => s.Progress?.CompletedUnits == 2); Assert.Equal(1, dispatcher.EnqueueCount); Assert.Equal(0, notifications);
    }
    [Fact]
    public async Task SettingsEditsOnlyDraft()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var vm = new SettingsViewModel(context); var confirmed = store.State.ConfirmedSettings; var original = vm.Draft;
        var edited = Settings(3, true, true, false, "/draft"); var sent = engine.SentCount;
        await vm.EditDraftAsync(edited);
        Assert.Same(confirmed, store.State.ConfirmedSettings); Assert.Equal(edited, store.State.SettingsDraft);
        Assert.Equal(original, vm.Draft); Assert.Equal(sent, engine.SentCount); await dispatcher.RunAsync();
        Assert.Equal(edited, vm.Draft); Assert.Same(confirmed, store.State.ConfirmedSettings); Assert.Equal(sent, engine.SentCount);
    }
    [Fact]
    public async Task CreateDraftRequiresEveryExplicitChoice()
    {
        var complete = SettingsViewModel.CreateDraft(1, EngineSource.Microphone, new EngineDevice.Default(),
            1, false, false, false, true, null);
        Assert.Equal(new EngineSettings(1, EngineSource.Microphone, new EngineDevice.Default(),
            1, false, false, false, null), complete);
        EngineSettings? Draft(int missing) => SettingsViewModel.CreateDraft(
            missing == 0 ? null : 1, missing == 1 ? null : EngineSource.Microphone,
            missing == 2 ? null : new EngineDevice.Default(), missing == 3 ? null : 1,
            missing == 4 ? null : false, missing == 5 ? null : false, missing == 6 ? null : false,
            missing != 7, null);
        for (var missing = 0; missing < 8; missing++) Assert.Null(Draft(missing));

        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var vm = new SettingsViewModel(context); var confirmed = store.State.ConfirmedSettings;
        await vm.EditDraftAsync(null);
        Assert.Same(confirmed, store.State.ConfirmedSettings); Assert.Null(store.State.SettingsDraft); Assert.False(vm.Commit.CanExecute(null));
        await vm.EditDraftAsync(complete);
        Assert.Same(confirmed, store.State.ConfirmedSettings); Assert.True(vm.Commit.CanExecute(null));
    }
    [Fact]
    public async Task DiagnosticsLoadingDoesNotInventCounters()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var vm = new DiagnosticsViewModel(context); var pendingChange = ChangedAfter(store, s => s.IsPending(EngineCommandName.DiagnosticsGet)); vm.Refresh.Execute(null); var request = await engine.NextRequestAsync();
        await ChangedTo(store, s => s.IsPending(EngineCommandName.DiagnosticsGet)); await pendingChange; await dispatcher.RunAsync(); Assert.True(vm.IsLoading); Assert.Null(vm.Usage);
        var usage = new EngineDecisionUsageSnapshot(7, 11, 5, 2, 1, 2, new EngineDecisionRequestUsage(4, 6, 3, 1), new EngineDecisionRequestUsage(3, 5, 2, 1));
        request.Complete(new EngineResult.DiagnosticsGet(new EngineDiagnosticsResult(EngineDiagnosticsScope.EngineProcess, new EngineDecisionUsage.Available(usage), EngineUnavailableCapability.None, EngineUnavailableCapability.None)));
        await vm.Refresh.Execution!; await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(100)); await dispatcher.RunAsync();
        Assert.False(vm.IsLoading); Assert.Equal(usage, vm.Usage);
        pendingChange = ChangedAfter(store, s => s.IsPending(EngineCommandName.ModelsInspect)); vm.InspectModels.Execute(null); request = await engine.NextRequestAsync(); await ChangedTo(store, s => s.IsPending(EngineCommandName.ModelsInspect)); await pendingChange;
        await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(100)); await dispatcher.RunAsync(); Assert.True(vm.IsInspectingModels);
        var modelFailure = Failure(EngineErrorCode.InvalidSettings, "invalid model metadata", EngineRecoveryAction.Retry);
        request.Complete(new EngineResult.ModelsInspect(new EngineModelsInspection(new EngineClauseTaggerInspection.Invalid(modelFailure))));
        await vm.InspectModels.Execution!; await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(100)); await dispatcher.RunAsync();
        Assert.False(vm.IsInspectingModels); Assert.Equal(modelFailure, Assert.IsType<EngineClauseTaggerInspection.Invalid>(vm.ModelsInspection!.ClauseTagger).Error);
        pendingChange = ChangedAfter(store, s => s.IsPending(EngineCommandName.DiagnosticsGet)); vm.Refresh.Execute(null); request = await engine.NextRequestAsync(); await ChangedTo(store, s => s.IsPending(EngineCommandName.DiagnosticsGet)); await pendingChange;
        await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(100)); await dispatcher.RunAsync(); Assert.True(vm.IsLoading); Assert.Equal(usage, vm.Usage);
        request.Reject(Failure(EngineErrorCode.Busy, "busy", EngineRecoveryAction.Retry)); await vm.Refresh.Execution!;
    }
    [Fact]
    public async Task LiveRowsProjectAndReconcileInsideDispatcher()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock); var live = new LiveViewModel(context);
        var sawSnapshotBeforeRows = false;
        live.PropertyChanged += (_, _) =>
        {
            Assert.True(dispatcher.IsRunningCallback);
            var emptyInSnapshot = live.Transcript.Tail is not { Rows.Length: > 0 };
            Assert.Equal(emptyInSnapshot, live.IsEmpty);
            if (!emptyInSnapshot && !sawSnapshotBeforeRows) { Assert.Empty(live.Rows); sawSnapshotBeforeRows = true; }
        };
        ((INotifyCollectionChanged)live.Rows).CollectionChanged += (_, change) =>
        {
            Assert.True(dispatcher.IsRunningCallback); Assert.NotEqual(NotifyCollectionChangedAction.Reset, change.Action);
            Assert.InRange(live.Rows.Count, 0, 200);
        };
        EngineTranscriptRow TranscriptRow(string id, long start, string text, EngineClauseState? clause = null) =>
            new(id, start, start, text, clause);
        var a = TranscriptRow("a", 65_000, "こんにちは🌸\n次の行", EngineClauseState.AwaitingNextSegment);
        var b = TranscriptRow("b", 125_000, "続き😊\n二行目");
        var d = TranscriptRow("d", 605_000, "本文");
        await store.SelectSessionAsync("session"); var watch = await engine.NextRequestAsync();
        watch.Complete(new EngineResult.TranscriptWatch(new EngineTranscriptPage("session", new EngineID(1), [a, b, d], null, null)));
        await ChangedTo(store, state => state.Transcript.Tail?.Revision == new EngineID(1));
        Assert.Empty(live.Rows); await dispatcher.RunAsync(); Assert.True(sawSnapshotBeforeRows); Assert.False(live.IsEmpty);
        Assert.Equal(new[]
        {
            new ShellTranscriptRowViewModel("a", a.Text, "01:05", "発話文の続き待ち"),
            new ShellTranscriptRowViewModel("b", b.Text, "02:05", ""),
            new ShellTranscriptRowViewModel("d", d.Text, "10:05", "")
        }, live.Rows);
        Assert.Equal(new[]
        {
            "01:05、こんにちは🌸\n次の行、発話文の続き待ち",
            "02:05、続き😊\n二行目",
            "10:05、本文"
        }, live.Rows.Select(row => row.AccessibleName));
        var stable = live.Rows[0]; var oldD = live.Rows[2];
        var progress = new EngineProgressPayload(EngineStage.ValidatingModels, 1, 2, null);
        engine.EmitBatch(Rows("session", EngineRowsKind.Changes), new EngineOutput(1, new EngineID(2), null, new EngineEvent.Progress(progress)));
        await ChangedTo(store, state => state.Progress == progress);
        await clock.WaitForTimerAsync(); await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(250));
        watch = await engine.NextRequestAsync();
        var changedD = TranscriptRow("d", 610_000, "更新本文");
        var added = TranscriptRow("e", 2_000, "追加");
        watch.Complete(new EngineResult.TranscriptWatch(new EngineTranscriptPage("session", new EngineID(2), [changedD, a, added], null, null)));
        await ChangedTo(store, state => state.Transcript.Tail?.Revision == new EngineID(2)); await dispatcher.RunAsync();
        Assert.Equal(new[]
        {
            new ShellTranscriptRowViewModel("d", "更新本文", "10:10", ""),
            new ShellTranscriptRowViewModel("a", a.Text, "01:05", "発話文の続き待ち"),
            new ShellTranscriptRowViewModel("e", "追加", "00:02", "")
        }, live.Rows);
        Assert.Equal("10:10、更新本文", live.Rows[0].AccessibleName);
        Assert.Equal("01:05、こんにちは🌸\n次の行、発話文の続き待ち", live.Rows[1].AccessibleName);
        Assert.Equal("00:02、追加", live.Rows[2].AccessibleName);
        Assert.Same(stable, live.Rows[1]); Assert.NotSame(oldD, live.Rows[0]);
        async Task RenderScreen(EngineScreen screen, ulong revision, string? expected)
        {
            engine.EmitBatch(new EngineOutput(1, new EngineID(revision), null,
                new EngineEvent.State(State(EngineSetupStatus.Ready, revision) with { Screen = screen })));
            await ChangedTo(store, state => state.Engine?.Revision == new EngineID(revision));
            await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(100)); await dispatcher.RunAsync(); Assert.Equal(expected, live.BadgeText);
        }
        await RenderScreen(EngineScreen.Live, 2, null);
        await RenderScreen(EngineScreen.Processing, 3, "残りを処理中");
        await RenderScreen(EngineScreen.Complete, 4, null);
        var failure = new EngineClientFailure("process exited", 7, Failure(EngineErrorCode.DeviceFailure, "final engine error", EngineRecoveryAction.Retry),
            new StderrSnapshot(System.Text.Encoding.UTF8.GetBytes("stderr details"), 0));
        engine.SignalFailure(failure); engine.CompleteFailure(failure);
        await ChangedTo(store, state => state.EngineFailure is { ExitCode: 7 });
        await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(100)); await dispatcher.RunAsync();
        Assert.Equal("a", live.Rows[1].RowID); Assert.False(live.IsEmpty);
    }
    private static async Task<ShellState> ChangedAfter(ShellStore store, Func<ShellState, bool> predicate)
    {
        var done = new TaskCompletionSource<ShellState>(TaskCreationOptions.RunContinuationsAsynchronously); EventHandler handler = null!;
        handler = (_, _) => { var state = store.State; if (predicate(state)) { store.Changed -= handler; done.TrySetResult(state); } };
        store.Changed += handler;
        try { return await done.Task.WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken); } finally { store.Changed -= handler; }
    }
    private sealed class TestDispatcher : IUiDispatcher
    {
        private readonly object _gate = new(); private readonly Queue<Action> _queue = new(); private int _running, _maximumPending, _enqueueCount, _renderCount; private TaskCompletionSource? _posted;
        public bool Reject { get; set; } public bool IsRunningCallback => Volatile.Read(ref _running) != 0;
        public int PendingCount { get { lock (_gate) return _queue.Count; } }
        public int MaximumPending { get { lock (_gate) return _maximumPending; } }
        public int EnqueueCount { get { lock (_gate) return _enqueueCount; } } public int RenderCount { get { lock (_gate) return _renderCount; } }
        public bool TryEnqueue(Action callback)
        {
            lock (_gate) { _enqueueCount++; if (Reject) return false; _queue.Enqueue(callback); _posted?.TrySetResult(); _posted = null; _maximumPending = Math.Max(_maximumPending, _queue.Count); return true; }
        }
        // Producers post from other threads (reducer, timer callbacks), so a caller that has only
        // caused a refresh must wait for the post to land before running it.
        public Task WaitForPostAsync(CancellationToken cancellationToken)
        {
            Task posted;
            lock (_gate) posted = _queue.Count > 0 ? Task.CompletedTask : (_posted ??= new(TaskCreationOptions.RunContinuationsAsynchronously)).Task;
            return posted.WaitAsync(TimeSpan.FromSeconds(10), cancellationToken);
        }
        public async Task RunAsync()
        {
            await WaitForPostAsync(TestContext.Current.CancellationToken);
            Run();
        }
        public void Run()
        {
            Action callback; lock (_gate) { if (!_queue.TryDequeue(out var queued)) throw new InvalidOperationException("No dispatcher callback is queued."); callback = queued; }
            Interlocked.Exchange(ref _running, 1); try { callback(); } finally { Interlocked.Exchange(ref _running, 0); lock (_gate) _renderCount++; }
        }
    }
    private sealed class TestFolderRevealer : IFolderRevealer
    {
        public string? RequestedPath { get; private set; }
        public Exception? Failure { get; set; }
        public Task RevealAsync(string path)
        {
            RequestedPath = path;
            return Failure is null ? Task.CompletedTask : Task.FromException(Failure);
        }
    }

    [Fact]
    public async Task StopRecordingRaceWithRecordingClearingDoesNotFailStore()
    {
        var engine = NewEngine();
        var clock = new ManualClock();
        await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher();
        using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context);
        engine.AutoResponse = command => command switch
        {
            EngineCommand.RecordingStop => new EngineResult.RecordingStop(new EngineSessionPayload("rec-1")),
            _ => new EngineResult.StateGet(store.State.Engine!)
        };

        var rev = store.State.Engine!.Revision.Value;
        for (var i = 0; i < 300 && store.State.Phase == ShellPhase.Running; i++)
        {
            var recordingState = store.State.Engine! with
            {
                Revision = new EngineID(++rev),
                Screen = EngineScreen.Live,
                Recording = new EngineRecordingState("rec-1", EngineSource.Microphone, new EngineDevice.Default(), EngineRecordingPhase.Recording)
            };
            EmitSessionState(engine, recordingState);
            await ChangedTo(store, state => state.Engine?.Revision == recordingState.Revision);

            var clearedState = recordingState with
            {
                Revision = new EngineID(++rev),
                Screen = EngineScreen.Idle,
                Recording = null
            };
            // Race clearing Recording on the background reducer thread against StopRecording.ExecuteAsync.
            var emitTask = Task.Run(() => EmitSessionState(engine, clearedState), TestContext.Current.CancellationToken);
            live.StopRecording.Execute(null);
            if (live.StopRecording.Execution is { } stopExec) await stopExec;
            await emitTask;
            await ChangedTo(store, state => state.Engine?.Revision == clearedState.Revision || state.Phase == ShellPhase.EngineFailed);
        }

        Assert.Null(store.State.StoreFailure);
        Assert.Equal(ShellPhase.Running, store.State.Phase);
    }
}
