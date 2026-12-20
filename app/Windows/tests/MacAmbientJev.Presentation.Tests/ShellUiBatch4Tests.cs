using MacAmbientJev.EngineClient;
using MacAmbientJev.Presentation;
using MacAmbientJev.Protocol;
using Xunit;

namespace MacAmbientJev.Presentation.Tests;

public sealed partial class ShellStoreTests
{
    [Fact]
    public async Task ReasonBarsDoNotRepeatTheStatusAlreadyShownInTheStatusRow()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock); var vm = new SessionsViewModel(context, new TestFolderRevealer());
        var inspection = WithoutTranscript(Readable("folder", "session", false, false, "保存済み音声がありません") with { ReprocessDisabledReason = "保存済み音声がありません", RetryDecisionsDisabledReason = "保存済み音声がありません", ExportDisabledReason = "保存済み音声がありません" });
        var inspect = store.SelectSavedSessionAsync(inspection); var request = await engine.NextRequestAsync();
        request.Complete(new EngineResult.SessionInspect(inspection)); await inspect; await RenderAsync(dispatcher, clock);
        Assert.Equal("保存済み音声がありません", vm.ExportDisabledReason);
        Assert.Null(vm.ExportReasonBarText);
        Assert.Null(vm.ActionReasonBarText);

        var unconfirmedEngine = NewEngine(); unconfirmedEngine.SettingsGetResponse = Task.FromException<EngineResult>(new EngineRequestException(Failure(EngineErrorCode.InvalidSettings, "設定未読込", EngineRecoveryAction.Retry)));
        var unconfirmedClock = new ManualClock(); await using var unconfirmedStore = await Start(unconfirmedEngine, unconfirmedClock);
        var unconfirmedDispatcher = new TestDispatcher(); using var unconfirmedContext = new ShellUiContext(unconfirmedStore, unconfirmedDispatcher, unconfirmedClock);
        var unconfirmedVm = new SessionsViewModel(unconfirmedContext, new TestFolderRevealer());
        var other = WithoutTranscript(Readable("folder-2", "session-2", false, false, "準備完了") with { ExportDisabledReason = null });
        var otherInspect = unconfirmedStore.SelectSavedSessionAsync(other); var otherRequest = await unconfirmedEngine.NextRequestAsync();
        otherRequest.Complete(new EngineResult.SessionInspect(other)); await otherInspect; await RenderAsync(unconfirmedDispatcher, unconfirmedClock);
        Assert.Equal("設定を保存してから書き出してください。", unconfirmedVm.ExportReasonBarText);
    }

    [Fact]
    public async Task EmptyStateShowsLoadingWordingWhileTheSelectedTranscriptIsBeingRead()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var sessions = new SessionsViewModel(context, new TestFolderRevealer()); var live = new LiveViewModel(context);
        Assert.False(live.IsLoadingTranscript); Assert.Equal("文字起こしはまだありません", live.EmptyTitle);
        var summary = Readable("saved-folder", "saved-session", false, false, "確定済み");
        sessions.Select.Execute(summary);
        var inspect = await engine.NextRequestAsync(); inspect.Complete(new EngineResult.SessionInspect(summary)); await sessions.Select.Execution!;
        var watch = await engine.NextRequestAsync();
        await ChangedTo(store, state => state.IsPending(EngineCommandName.TranscriptWatch)); await RenderAsync(dispatcher, clock);
        Assert.True(live.IsLoadingTranscript); Assert.Equal("文字起こしを読み込んでいます", live.EmptyTitle);
        watch.Complete(new EngineResult.TranscriptWatch(Page("saved-session", 1, "本文", null, null)));
        await ChangedTo(store, state => state.Transcript.Tail is not null); await RenderAsync(dispatcher, clock);
        Assert.False(live.IsLoadingTranscript); Assert.Equal("文字起こしはまだありません", live.EmptyTitle);
    }

    [Theory]
    [InlineData("", "00:05、本文")]
    [InlineData("発話文の続き待ち", "00:05、本文、発話文の続き待ち")]
    public void TranscriptRowAccessibleNameUsesJapaneseSeparatorsAndWaitingText(string waiting, string expected) =>
        Assert.Equal(expected, new ShellTranscriptRowViewModel("row", "本文", "00:05", waiting).AccessibleName);
}
