using MacAmbientJev.Presentation;
using MacAmbientJev.Protocol;
using Xunit;

namespace MacAmbientJev.Presentation.Tests;

public sealed partial class ShellStoreTests
{
    [Fact]
    public async Task RowDetailsSendsCurrentRowPayloadAndPreservesEngineText()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        await SelectReady(store, engine, "A", Page("A", 7, "row", null, null));
        await store.ReportCommandErrorAsync("prior command error");
        var read = store.ReadRowDetailsAsync("row"); var request = await engine.NextRequestAsync();
        Assert.Equal(new EngineTranscriptRowDetailsPayload("A", new EngineID(7), "row"),
            Assert.IsType<EngineCommand.TranscriptRowDetails>(request.Command).Payload);
        const string text = "classified — エンジン提供の表示";
        request.Complete(new EngineResult.TranscriptRowDetails(new EngineTranscriptRowDetailsPage(
            "A", new EngineID(7), "row", EngineClauseState.Classified, text)));
        Assert.Equal(new RowDetailsRead.Read(text), await read);
        Assert.Null(store.State.CommandError);
    }

    [Fact]
    public async Task RowDetailsStaleRevisionIsSupersededWithoutError()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        await SelectReady(store, engine, "A", Page("A", 7, "row", null, null));
        var read = store.ReadRowDetailsAsync("row"); var request = await engine.NextRequestAsync();
        request.Reject(Failure(EngineErrorCode.StaleRevision, "revision moved", EngineRecoveryAction.Retry));
        Assert.IsType<RowDetailsRead.Superseded>(await read);
        Assert.Null(store.State.CommandError); Assert.Null(store.State.LastError);
    }

    [Fact]
    public async Task RowDetailsResultIsSupersededWhenLatestWatchChangesRevision()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        await SelectReady(store, engine, "A", Page("A", 7, "row", null, null));
        var read = store.ReadRowDetailsAsync("row"); var details = await engine.NextRequestAsync();
        await store.ReturnToLatestAsync(); await clock.WaitForTimerAsync(); clock.Advance(TimeSpan.FromMilliseconds(250));
        var watch = await engine.NextRequestAsync();
        watch.Complete(new EngineResult.TranscriptWatch(Page("A", 8, "row", null, null)));
        await ChangedTo(store, state => state.Transcript.Tail?.Revision == new EngineID(8));
        details.Complete(new EngineResult.TranscriptRowDetails(new EngineTranscriptRowDetailsPage(
            "A", new EngineID(7), "row", EngineClauseState.Classified, "old details")));
        Assert.IsType<RowDetailsRead.Superseded>(await read);
        Assert.Null(store.State.CommandError); Assert.Null(store.State.LastError);
    }

    [Fact]
    public async Task RowDetailsRowNotFoundAppearsInLiveErrorNotice()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        await SelectReady(store, engine, "A", Page("A", 7, "row", null, null));
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock);
        var live = new LiveViewModel(context); var read = live.ReadRowDetailsAsync("row");
        var request = await engine.NextRequestAsync(); const string message = "指定された文字起こし行は見つかりませんでした";
        request.Reject(Failure(EngineErrorCode.RowNotFound, message, EngineRecoveryAction.Retry));
        Assert.IsType<RowDetailsRead.Failed>(await read);
        dispatcher.Run();
        Assert.Contains(live.Notices, notice => notice.Severity == ShellNoticeSeverity.Error &&
            notice.Message.Contains(message, StringComparison.Ordinal));
    }

    [Fact]
    public async Task RowDetailsUnknownRowFailsWithoutSendingRequest()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        await SelectReady(store, engine, "A", Page("A", 7, "row", null, null));
        var sent = engine.SentCount; var result = await store.ReadRowDetailsAsync("unknown");
        Assert.IsType<RowDetailsRead.Failed>(result);
        Assert.Equal("The requested row is not in the current transcript tail.", store.State.CommandError);
        Assert.Equal(sent, engine.SentCount);
    }
}
