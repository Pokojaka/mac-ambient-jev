using MacAmbientJev.Presentation;
using MacAmbientJev.Protocol;
using Xunit;

namespace MacAmbientJev.Presentation.Tests;

public sealed partial class ShellStoreTests
{
    [Fact]
    public async Task SelectingAnotherSessionStartsFollowingAgain()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        await SelectReady(store, engine, "A", Page("A", 1, "a", null, null));
        await store.UserScrolledAsync(); Assert.False(store.State.Transcript.Follow);
        await store.SelectSessionAsync("B");
        Assert.Equal("B", store.State.Transcript.SessionID); Assert.True(store.State.Transcript.Follow);
    }

    [Fact]
    public async Task InspectionRefreshKeepsPreviousInspectionUntilReplyAndAfterFailure()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var session = WithoutTranscript(Readable("keep-folder", "keep-session", false, false, "保持"));
        var selection = store.SelectSavedSessionAsync(session);
        (await engine.NextRequestAsync()).Complete(new EngineResult.SessionInspect(session));
        Assert.True(await selection);

        var state = store.State.Engine! with { Revision = new EngineID(store.State.Engine!.Revision.Value + 1), Queue = [new EngineQueuedOperation("other", EngineStage.Asr)] };
        EmitSessionState(engine, state);
        var refresh = await engine.NextRequestAsync();
        Assert.IsType<EngineCommand.SessionInspect>(refresh.Command);
        Assert.Same(session, store.State.SessionInspection);
        refresh.Reject(Failure(EngineErrorCode.Filesystem, "inspect failed", EngineRecoveryAction.Retry));
        await SelectedInspectionRefreshIdle(store);
        Assert.Same(session, store.State.SessionInspection); Assert.Equal("keep-folder", store.State.SelectedFolderID);
        Assert.Equal(EngineErrorCode.Filesystem, store.State.LastError!.Code);
    }

    [Fact]
    public async Task ConcurrentRowDetailsReadIsSupersededWithoutError()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        await SelectReady(store, engine, "A", new EngineTranscriptPage("A", new EngineID(7), [Row("r1", 1, "one"), Row("r2", 2, "two")], null, null));
        var first = store.ReadRowDetailsAsync("r1"); var request = await engine.NextRequestAsync();
        var second = await store.ReadRowDetailsAsync("r2");
        Assert.IsType<RowDetailsRead.Superseded>(second); Assert.Null(store.State.CommandError);
        request.Complete(new EngineResult.TranscriptRowDetails(new EngineTranscriptRowDetailsPage("A", new EngineID(7), "r1", EngineClauseState.Classified, "text")));
        Assert.IsType<RowDetailsRead.Read>(await first);
    }

    [Fact]
    public async Task AutomaticSessionListRefreshKeepsCurrentPage()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        await store.SetSessionsVisibleAsync(true);
        var open = await engine.NextRequestAsync(); AssertReload(open);
        open.Complete(new EngineResult.SessionList(SessionPage("p0", "c1", null))); await SessionsRefreshIdle(store);
        var next = store.ListSessionsAsync(ShellPageMove.Next); var nextRequest = await engine.NextRequestAsync();
        Assert.Equal("c1", Assert.IsType<EngineCommand.SessionList>(nextRequest.Command).Payload.Cursor);
        nextRequest.Complete(new EngineResult.SessionList(SessionPage("p1", null, "b0"))); Assert.True(await next);
        Assert.Equal(1, store.State.Sessions.Index);

        var state = store.State.Engine! with { Revision = new EngineID(store.State.Engine!.Revision.Value + 1), Queue = [new EngineQueuedOperation("other", EngineStage.Asr)] };
        EmitSessionState(engine, state);
        var reload = await engine.NextRequestAsync(); AssertReload(reload);
        reload.Complete(new EngineResult.SessionList(SessionPage("p0-new", "c2", null)));
        var again = await engine.NextRequestAsync();
        Assert.Equal("c2", Assert.IsType<EngineCommand.SessionList>(again.Command).Payload.Cursor);
        Assert.Equal(1, store.State.Sessions.Index); Assert.Equal("p1", store.State.Sessions.Current!.Sessions[0].FolderID);
        again.Complete(new EngineResult.SessionList(SessionPage("p1-new", null, "b0-new")));
        await SessionsRefreshIdle(store);
        Assert.Equal(1, store.State.Sessions.Index); Assert.Equal("p1-new", store.State.Sessions.Current!.Sessions[0].FolderID);
    }
}
