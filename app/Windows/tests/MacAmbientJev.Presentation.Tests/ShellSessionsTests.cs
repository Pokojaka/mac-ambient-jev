using System.IO;
using MacAmbientJev.EngineClient;
using MacAmbientJev.Presentation;
using MacAmbientJev.Protocol;
using Xunit;

namespace MacAmbientJev.Presentation.Tests;

public sealed partial class ShellStoreTests
{
    [Fact]
    public async Task SavedSessionsShowEngineStoppedWithoutLastError()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock); var vm = new SessionsViewModel(context, new TestFolderRevealer());
        var current = store.State.Engine!;
        var recording = current with { Revision = new EngineID(current.Revision.Value + 1), Recording = new EngineRecordingState("active", EngineSource.Microphone, new EngineDevice.Default(), EngineRecordingPhase.Recording) };
        engine.EmitBatch(new EngineOutput(1, recording.Revision, null, new EngineEvent.State(recording)));
        await ChangedTo(store, state => state.Engine?.Revision == recording.Revision); await RenderAsync(dispatcher, clock);
        var failure = new EngineClientFailure("process exited", 7, null, new StderrSnapshot([], 0));
        engine.SignalFailure(failure); engine.CompleteFailure(failure);
        await ChangedTo(store, state => state.Phase == ShellPhase.EngineFailed); await RenderAsync(dispatcher, clock);
        const string reason = "文字起こしエンジンが停止しました。アプリを終了して起動し直してください。";
        Assert.Null(vm.LastError);
        Assert.Equal(reason, vm.EngineFailureText); Assert.Equal(reason, vm.SelectionDisabledReason); Assert.Equal(reason, vm.ExportDisabledReason);
        Assert.Null(vm.SelectionReasonBarText); Assert.Null(vm.ExportReasonBarText); Assert.Null(vm.ActionReasonBarText);
    }

    [Fact]
    public async Task SavedSessionsExplainModelPreparationFailureWithoutLastError()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock); var vm = new SessionsViewModel(context, new TestFolderRevealer());
        const string folder = "failed-model-folder";
        engine.AutoResponse = command => command switch
        {
            EngineCommand.SessionInspect inspect => new EngineResult.SessionInspect(WithoutTranscript(Readable(inspect.Payload.FolderID, "failed-model-session", false, false, "通常の検査状態") with { ReprocessDisabledReason = "モデルの準備に失敗しました。「設定」の「モデルを準備」で再試行してください。", RetryDecisionsDisabledReason = "モデルの準備に失敗しました。「設定」の「モデルを準備」で再試行してください。" })),
            _ => throw new NotSupportedException($"Unexpected command: {command.Name}.")
        };
        var current = store.State.Engine!;
        var failed = current with { Revision = new EngineID(current.Revision.Value + 1), Presentation = current.Presentation with { PreparationPhase = EnginePreparationPhase.Failed, PreparationStatusText = "raw model error" } };
        engine.EmitBatch(new EngineOutput(1, failed.Revision, null, new EngineEvent.State(failed)));
        await ChangedTo(store, state => state.Engine?.Revision == failed.Revision); await RenderAsync(dispatcher, clock);
        var session = WithoutTranscript(Readable(folder, "failed-model-session", false, false, "通常の検査状態") with { ReprocessDisabledReason = "モデルの準備に失敗しました。「設定」の「モデルを準備」で再試行してください。", RetryDecisionsDisabledReason = "モデルの準備に失敗しました。「設定」の「モデルを準備」で再試行してください。" });
        Assert.True(await store.SelectSavedSessionAsync(session)); await RenderAsync(dispatcher, clock);
        Assert.Null(vm.LastError); Assert.Equal("通常の検査状態", vm.Inspection!.StatusText);
        Assert.False(vm.Reprocess.CanExecute(null)); Assert.False(vm.RetryDecisions.CanExecute(null));
        const string reason = "モデルの準備に失敗しました。「設定」の「モデルを準備」で再試行してください。";
        Assert.Equal(reason, vm.ActionDisabledReason); Assert.Equal(reason, vm.ModelPreparationFailureText); Assert.Null(vm.ActionReasonBarText);
    }

    [Fact]
    public async Task SelectionInspectsFolderIncludingUnreadable()
    {
        var engine = new SessionInspectClient(NewEngine()); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var summary = new EngineSessionSummary("opaque-folder", null, EngineSessionStatus.Unreadable,
            Failure(EngineErrorCode.InvalidSettings, "読み取り不能の理由", EngineRecoveryAction.Retry), "一覧の名前", "一覧の状態",
            "/engine/actual/session", null, null, "読み取れません", "読み取れません", "読み取れません", new EngineSessionMetadata.Unreadable("一覧の理由"));
        var response = summary with { DisplayName = "engine response name", StatusText = "エンジン検査状態" };
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock); var vm = new SessionsViewModel(context, new TestFolderRevealer());
        var sentBeforeSelection = engine.SentCount;
        Assert.True(vm.Select.CanExecute(summary)); vm.Select.Execute(summary); vm.Select.Execute(summary);
        var request = await engine.NextRequestAsync();
        await ChangedTo(store, state => state.IsPending(EngineCommandName.SessionInspect));
        Assert.False(vm.CanSelectSession); Assert.False(vm.Select.CanExecute(summary));
        Assert.Equal("opaque-folder", Assert.IsType<EngineCommand.SessionInspect>(request.Command).Payload.FolderID);
        Assert.Equal(sentBeforeSelection + 1, engine.SentCount);
        request.Complete(new EngineResult.SessionInspect(response));
        await vm.Select.Execution!; await RenderAsync(dispatcher, clock);
        Assert.Equal("opaque-folder", vm.SelectedFolderID);
        Assert.Same(response, vm.Inspection); Assert.Equal("エンジン検査状態", vm.Inspection!.StatusText);
        Assert.Null(vm.Inspection.SessionID); Assert.Null(store.State.Transcript.SessionID);
        var recording = State(EngineSetupStatus.Ready, 2) with { Recording = new EngineRecordingState("active", EngineSource.Microphone, new EngineDevice.Default(), EngineRecordingPhase.Recording) };
        engine.EmitBatch(new EngineOutput(1, new EngineID(2), null, new EngineEvent.State(recording)));
        await ChangedTo(store, state => state.Engine?.Revision == new EngineID(2)); await RenderAsync(dispatcher, clock);
        Assert.False(vm.CanSelectSession); Assert.False(vm.Select.CanExecute(summary)); var sent = engine.SentCount;
        Assert.False(await store.SelectSavedSessionAsync(summary)); Assert.Equal(sent, engine.SentCount);
    }

    [Fact]
    public async Task ActionsRequireEnginePermission()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        const string folder = "opaque-readable-folder", session = "engine-session";
        var allowReprocess = false; var allowRetry = false; var status = "初回検査"; var requests = new List<EngineCommand>();
        engine.AutoResponse = command => { requests.Add(command); return command switch
        {
            EngineCommand.SessionInspect inspect => new EngineResult.SessionInspect(WithoutTranscript(Readable(inspect.Payload.FolderID, session, allowReprocess, allowRetry, status))),
            EngineCommand.SessionReprocess action => new EngineResult.SessionReprocess(new EngineSessionPayload(action.Payload.SessionID)),
            EngineCommand.SessionRetryDecisions action => new EngineResult.SessionRetryDecisions(new EngineSessionPayload(action.Payload.SessionID)),
            _ => throw new NotSupportedException($"Unexpected command: {command.Name}.")
        }; };
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock); var vm = new SessionsViewModel(context, new TestFolderRevealer());
        var candidate = WithoutTranscript(Readable(folder, session, false, false, "一覧")); Assert.True(await store.SelectSavedSessionAsync(candidate)); await RenderAsync(dispatcher, clock);
        Assert.False(vm.Reprocess.CanExecute(null)); Assert.False(vm.RetryDecisions.CanExecute(null));
        var sent = engine.SentCount; Assert.False(await store.ReprocessSessionAsync()); Assert.False(await store.RetrySessionDecisionsAsync()); Assert.Equal(sent, engine.SentCount);
        var pending = new List<(EngineCommandName Name, bool Select, bool Reprocess, bool Retry)>();
        store.Changed += (_, _) =>
        {
            foreach (var name in new[] { EngineCommandName.SessionReprocess, EngineCommandName.SessionRetryDecisions })
                if (store.State.IsPending(name)) pending.Add((name, vm.Select.CanExecute(candidate), vm.Reprocess.CanExecute(null), vm.RetryDecisions.CanExecute(null)));
        };
        foreach (var retry in new[] { false, true })
        {
            allowReprocess = !retry; allowRetry = retry; status = retry ? "再試行可能" : "再処理可能";
            Assert.True(await store.SelectSavedSessionAsync(candidate)); await RenderAsync(dispatcher, clock);
            Assert.Equal(!retry, vm.Reprocess.CanExecute(null)); Assert.Equal(retry, vm.RetryDecisions.CanExecute(null));
            Assert.Equal(retry ? "処理待ちが上限に達しているため処理を開始できません" : "保留中の判定がありません", vm.ActionDisabledReason);
            allowReprocess = false; allowRetry = false; status = "操作後の新しい検査";
            var before = requests.Count; var action = retry ? vm.RetryDecisions : vm.Reprocess;
            action.Execute(null); action.Execute(null); await action.Execution!;
            await SelectedInspectionRefreshIdle(store); await RenderAsync(dispatcher, clock);
            Assert.Equal(before + 2, requests.Count);
            if (retry) Assert.Equal(session, Assert.IsType<EngineCommand.SessionRetryDecisions>(requests[before]).Payload.SessionID);
            else Assert.Equal(session, Assert.IsType<EngineCommand.SessionReprocess>(requests[before]).Payload.SessionID);
            Assert.Equal(folder, Assert.IsType<EngineCommand.SessionInspect>(requests[before + 1]).Payload.FolderID);
            Assert.Equal("操作後の新しい検査", vm.Inspection!.StatusText);
            Assert.NotNull(vm.Inspection.ReprocessDisabledReason); Assert.NotNull(vm.Inspection.RetryDecisionsDisabledReason);
            var name = retry ? EngineCommandName.SessionRetryDecisions : EngineCommandName.SessionReprocess;
            Assert.Contains(pending, observation => observation.Name == name && !observation.Select && !observation.Reprocess && !observation.Retry);
        }
    }

    [Fact]
    public async Task SavedSessionActionsShowEngineReasonsInsteadOfStatusText()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock); var vm = new SessionsViewModel(context, new TestFolderRevealer());
        const string processingReason = "処理待ちが上限に達しているため処理を開始できません";
        const string exportReason = "このセッションは書き出し中です";
        var summary = WithoutTranscript(Readable("folder", "session", false, false, "文字起こしあり"));
        var inspect = store.SelectSavedSessionAsync(summary); var request = await engine.NextRequestAsync();
        request.Complete(new EngineResult.SessionInspect(summary)); await inspect; await RenderAsync(dispatcher, clock);
        Assert.Equal((processingReason, exportReason, processingReason, exportReason),
            (vm.ActionDisabledReason, vm.ExportDisabledReason, vm.ActionReasonBarText, vm.ExportReasonBarText));
    }

    [Fact]
    public async Task RetryReasonIsShownWhenReprocessingIsAllowed()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock); var vm = new SessionsViewModel(context, new TestFolderRevealer());
        const string reason = "保留中の判定がありません";
        var summary = WithoutTranscript(Readable("folder", "session", true, false, "文字起こしあり"));
        var inspect = store.SelectSavedSessionAsync(summary); var request = await engine.NextRequestAsync();
        request.Complete(new EngineResult.SessionInspect(summary)); await inspect; await RenderAsync(dispatcher, clock);
        Assert.True(vm.Reprocess.CanExecute(null)); Assert.False(vm.RetryDecisions.CanExecute(null));
        Assert.Equal(reason, vm.ActionDisabledReason); Assert.Equal(reason, vm.ActionReasonBarText);
    }

    [Fact]
    public async Task RevealFailureSurvivesPreparationRefreshOfVisibleSessionsAndInspection()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        const string folder = "opaque-folder", path = "/engine/actual/missing", error = "録音フォルダが見つかりません: /engine/actual/missing";
        var inspection = WithoutTranscript(Readable(folder, "saved-session", false, false, "検査済み")) with { FolderPath = path };
        var dispatcher = new TestDispatcher(); var revealer = new TestFolderRevealer { Failure = new DirectoryNotFoundException(error) };
        using var context = new ShellUiContext(store, dispatcher, clock); var vm = new SessionsViewModel(context, revealer);

        await store.SetSessionsVisibleAsync(true);
        var initialList = await engine.NextRequestAsync();
        Assert.Equal(EngineCommandName.SessionList, initialList.Command.Name);
        initialList.Complete(new EngineResult.SessionList(new EngineSessionListResult([inspection], null, null)));
        await SessionsRefreshIdle(store);
        var selection = store.SelectSavedSessionAsync(inspection);
        var initialInspection = await engine.NextRequestAsync();
        Assert.Equal(folder, Assert.IsType<EngineCommand.SessionInspect>(initialInspection.Command).Payload.FolderID);
        initialInspection.Complete(new EngineResult.SessionInspect(inspection));
        Assert.True(await selection);
        await RenderAsync(dispatcher, clock);

        var sent = engine.SentCount; vm.RevealFolder.Execute(null); await vm.RevealFolder.Execution!; await RenderAsync(dispatcher, clock);
        Assert.Equal(path, revealer.RequestedPath);
        Assert.Equal(error, vm.CommandError);
        Assert.Equal(ShellPhase.Running, store.State.Phase); Assert.Null(store.State.StoreFailure);
        Assert.Equal(sent, engine.SentCount);

        var currentEngineState = store.State.Engine!;
        var changedEngineState = currentEngineState with
        {
            Revision = new EngineID(currentEngineState.Revision.Value + 1),
            Presentation = currentEngineState.Presentation with
            {
                PreparationPhase = EnginePreparationPhase.Preparing,
                PreparationStatusText = "モデルを準備しています"
            }
        };
        engine.EmitBatch(new EngineOutput(1, changedEngineState.Revision, null, new EngineEvent.State(changedEngineState)));
        var admitted = await ChangedTo(store, state => state.Engine?.Revision == changedEngineState.Revision &&
            state.IsPending(EngineCommandName.SessionList) && state.IsPending(EngineCommandName.SessionInspect));
        Assert.Equal(error, admitted.CommandError);
        var refreshRequests = new[] { await engine.NextRequestAsync(), await engine.NextRequestAsync() };
        var listRequest = Assert.Single(refreshRequests, request => request.Command.Name == EngineCommandName.SessionList);
        var inspectionRequest = Assert.Single(refreshRequests, request => request.Command.Name == EngineCommandName.SessionInspect);
        Assert.Equal(folder, Assert.IsType<EngineCommand.SessionInspect>(inspectionRequest.Command).Payload.FolderID);

        listRequest.Complete(new EngineResult.SessionList(new EngineSessionListResult(
            [inspection with { StatusText = "preparation list refresh" }], null, null)));
        var listed = await ChangedTo(store, state => state.Sessions.Current?.Sessions.SingleOrDefault()?.StatusText == "preparation list refresh");
        Assert.Equal(error, listed.CommandError);
        inspectionRequest.Complete(new EngineResult.SessionInspect(inspection with { StatusText = "preparation inspection refresh" }));
        var refreshed = await ChangedTo(store, state => state.SessionInspection?.StatusText == "preparation inspection refresh");
        Assert.Equal(error, refreshed.CommandError);
        await SessionsRefreshIdle(store); await SelectedInspectionRefreshIdle(store);

        Assert.Equal(error, store.State.CommandError);
        Assert.Equal("preparation inspection refresh", store.State.SessionInspection!.StatusText);
        Assert.Equal(sent + 2, engine.SentCount);
    }

    private static EngineSessionSummary Readable(string folder, string session, bool reprocess, bool retry, string status) =>
        new(folder, session, EngineSessionStatus.Complete, null, "Engine display", status, "/engine/actual/session", null, null,
            reprocess ? null : "処理待ちが上限に達しているため処理を開始できません",
            retry ? null : reprocess ? "保留中の判定がありません" : "処理待ちが上限に達しているため処理を開始できません",
            "このセッションは書き出し中です", new EngineSessionMetadata.Readable(1, new EngineSessionSource.Microphone(), new EngineSessionAudio.Available(), true));

    private static EngineSessionSummary WithoutTranscript(EngineSessionSummary summary)
    {
        if (summary.Metadata is not EngineSessionMetadata.Readable metadata)
            throw new InvalidOperationException("A transcript-free selection requires readable metadata.");
        return summary with { Metadata = metadata with { HasTranscript = false } };
    }

    private static async Task<ShellStore> Start(SessionInspectClient engine, TimeProvider clock)
    {
        var store = new ShellStore(engine, clock);
        await store.Initialization.WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken);
        return store;
    }

    private static async Task RenderAsync(TestDispatcher dispatcher, ManualClock clock)
    {
        using var wait = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        try
        {
            var post = dispatcher.WaitForPostAsync(wait.Token);
            var registration = clock.WaitForTimerRegistrationAsync(wait.Token).AsTask();
            if (await Task.WhenAny(post, registration) == registration && !post.IsCompleted && await registration)
                clock.Advance(TimeSpan.FromMilliseconds(100));
            await post;
            dispatcher.Run();
        }
        finally { wait.Cancel(); }
    }

    private sealed class SessionInspectClient(Fake inner) : IEngineClient
    {
        private readonly TaskCompletionSource<SessionInspectRequest> _request = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private int _sentCount;

        public int SentCount => inner.SentCount + Volatile.Read(ref _sentCount);
        public Task<EngineResult> Hello => inner.Hello;
        public Task<EngineResult> SendAsync(EngineCommand command)
        {
            if (command is not EngineCommand.SessionInspect) return inner.SendAsync(command);
            Interlocked.Increment(ref _sentCount);
            var result = new TaskCompletionSource<EngineResult>(TaskCreationOptions.RunContinuationsAsynchronously);
            if (!_request.TrySetResult(new SessionInspectRequest(command, result))) throw new InvalidOperationException("Unexpected second session inspection request.");
            return result.Task;
        }
        public Task<SessionInspectRequest> NextRequestAsync() => _request.Task.WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken);
        public IReadOnlyList<EngineOutput> DrainEvents() => inner.DrainEvents();
        public void EmitBatch(params EngineOutput[] events) => inner.EmitBatch(events);
        public Task WaitForEventsAsync(CancellationToken cancellationToken) => inner.WaitForEventsAsync(cancellationToken);
        public Task<EngineClientState> Completion => inner.Completion;
        public EngineClientState State => inner.State;
        public EngineClientFailure? Failure => inner.Failure;
    }

    private sealed record SessionInspectRequest(EngineCommand Command, TaskCompletionSource<EngineResult> Result)
    {
        public void Complete(EngineResult result) => Result.TrySetResult(result);
    }
}
