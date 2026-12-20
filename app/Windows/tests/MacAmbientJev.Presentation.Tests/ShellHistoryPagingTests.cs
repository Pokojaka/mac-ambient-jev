using MacAmbientJev.EngineClient;
using MacAmbientJev.Presentation;
using MacAmbientJev.Protocol;
using Xunit;

namespace MacAmbientJev.Presentation.Tests;

public sealed partial class ShellStoreTests
{
    [Fact]
    public async Task HistoryPagesReplaceTailRowsUntilReturnToLatest()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock); var live = new LiveViewModel(context);
        await SelectReady(store, engine, "A", Page("A", 1, "tail", null, null)); var tailStart = clock.GetTimestamp(); await RenderAsync(dispatcher, clock);
        Assert.Equal(new[] { "tail" }, live.Rows.Select(row => row.Text));
        Assert.True(live.ShowsReadFromStart); Assert.False(live.IsShowingHistory);
        Assert.True(live.ReadFromStart.CanExecute(null)); Assert.False(live.PreviousPage.CanExecute(null)); Assert.False(live.NextPage.CanExecute(null));

        live.ReadFromStart.Execute(null); var first = await engine.NextRequestAsync();
        var read = Assert.IsType<EngineCommand.TranscriptRead>(first.Command).Payload; Assert.Null(read.Cursor); Assert.Null(read.Revision);
        Assert.False(live.ReadFromStart.CanExecute(null));
        first.Complete(new EngineResult.TranscriptRead(Page("A", 44, "p1", "next-1", null))); await live.ReadFromStart.Execution!; await RenderAsync(dispatcher, clock);
        Assert.Equal(new[] { "p1" }, live.Rows.Select(row => row.Text)); Assert.True(live.IsShowingHistory); Assert.False(live.IsFollowing);
        Assert.Equal("過去のページを表示中", live.BadgeText); Assert.False(live.ShowsReadFromStart);
        Assert.False(live.PreviousPage.CanExecute(null)); Assert.True(live.NextPage.CanExecute(null));

        live.NextPage.Execute(null); var second = await engine.NextRequestAsync();
        read = Assert.IsType<EngineCommand.TranscriptRead>(second.Command).Payload; Assert.Equal("next-1", read.Cursor); Assert.Equal(new EngineID(44), read.Revision);
        second.Complete(new EngineResult.TranscriptRead(Page("A", 44, "p2", null, "prev-1"))); await live.NextPage.Execution!; await RenderAsync(dispatcher, clock);
        Assert.Equal(new[] { "p2" }, live.Rows.Select(row => row.Text));
        Assert.True(live.PreviousPage.CanExecute(null)); Assert.False(live.NextPage.CanExecute(null));

        var progress = new EngineProgressPayload(EngineStage.ValidatingModels, 1, 2, null);
        engine.EmitBatch(Rows("A", EngineRowsKind.Changes), new EngineOutput(1, new EngineID(1), null, new EngineEvent.Progress(progress)));
        await ChangedTo(store, s => s.Progress == progress); await clock.WaitForTimerDueAtAsync(tailStart + TimeSpan.FromMilliseconds(250).Ticks); clock.Advance(TimeSpan.FromMilliseconds(250));
        var watch = await engine.NextRequestAsync(); tailStart = clock.GetTimestamp(); watch.Complete(new EngineResult.TranscriptWatch(Page("A", 2, "tail2", null, null)));
        await ChangedTo(store, s => s.Transcript.Tail?.Revision == new EngineID(2)); await RenderAsync(dispatcher, clock);
        Assert.Equal(new[] { "p2" }, live.Rows.Select(row => row.Text)); Assert.True(live.HasNewUpdates);

        Assert.True(live.ReturnToLatest.CanExecute(null)); live.ReturnToLatest.Execute(null); await live.ReturnToLatest.Execution!; await RenderAsync(dispatcher, clock);
        Assert.Equal(new[] { "tail2" }, live.Rows.Select(row => row.Text)); Assert.False(live.IsShowingHistory); Assert.True(live.IsFollowing);
        Assert.False(live.PreviousPage.CanExecute(null)); Assert.False(live.NextPage.CanExecute(null)); Assert.True(live.ReadFromStart.CanExecute(null));
        await clock.WaitForTimerDueAtAsync(tailStart + TimeSpan.FromMilliseconds(250).Ticks); clock.Advance(TimeSpan.FromMilliseconds(250));
        watch = await engine.NextRequestAsync(); watch.Complete(new EngineResult.TranscriptWatch(Page("A", 3, "tail3", null, null)));
        await ChangedTo(store, s => s.Transcript.Tail?.Revision == new EngineID(3));
    }

    [Fact]
    public async Task HistoryButtonsAreDisabledWithoutSelectionAndWhileReadPending()
    {
        var engine = NewEngine(); var clock = new ManualClock(); await using var store = await Start(engine, clock);
        var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock); var live = new LiveViewModel(context);
        Assert.False(live.ReadFromStart.CanExecute(null)); Assert.False(live.PreviousPage.CanExecute(null)); Assert.False(live.NextPage.CanExecute(null));
        await SelectReady(store, engine, "A", Page("A", 1, "tail", null, null));
        var read = store.ReadHistoryAsync(ShellPageMove.Reload); var request = await engine.NextRequestAsync();
        Assert.False(live.ReadFromStart.CanExecute(null)); Assert.False(live.PreviousPage.CanExecute(null)); Assert.False(live.NextPage.CanExecute(null));
        request.Complete(new EngineResult.TranscriptRead(Page("A", 44, "p1", "next-1", "prev-0"))); Assert.True(await read);
        Assert.True(live.PreviousPage.CanExecute(null)); Assert.True(live.NextPage.CanExecute(null)); Assert.Equal("前のページ", live.PreviousPageLabel); Assert.Equal("次のページ", live.NextPageLabel);
    }

    [Fact]
    public async Task ChangeExportDestinationPicksSavesAndExportsOnlyWithConfiguredDestination()
    {
        foreach (var configured in new string?[] { null, @"D:\書き込めない場所" })
        {
            var engine = NewEngine();
            if (configured is not null) engine.SettingsGetResponse = Response(SettingsResult(7, Settings(2, false, false, false, configured)));
            var clock = new ManualClock(); await using var store = await Start(engine, clock);
            var dispatcher = new TestDispatcher(); using var context = new ShellUiContext(store, dispatcher, clock); var vm = new SessionsViewModel(context, new TestFolderRevealer());
            const string folder = "folder", session = "session", destination = @"D:\選び直した書き出し先";
            var inspection = WithoutTranscript(Readable(folder, session, false, false, "準備完了") with { ExportDisabledReason = null });
            var inspect = store.SelectSavedSessionAsync(inspection); var request = await engine.NextRequestAsync(); request.Complete(new EngineResult.SessionInspect(inspection)); await inspect; await RenderAsync(dispatcher, clock);
            var picker = new TestPathPicker(null, destination); Assert.Equal("書き出し先を変更…", vm.ChangeExportDestinationLabel);
            Assert.Equal(configured is not null, vm.ChangeExportDestination.CanExecute(picker)); Assert.False(vm.ChangeExportDestination.CanExecute(null));
            if (configured is null) continue;

            var confirmed = store.State.ConfirmedSettings!; vm.ChangeExportDestination.Execute(picker); var execution = vm.ChangeExportDestination.Execution!;
            request = await engine.NextRequestAsync(); var replace = Assert.IsType<EngineCommand.SettingsReplace>(request.Command).Payload;
            Assert.Equal(confirmed.Settings with { ExportDestinationPath = destination }, replace.Settings); Assert.Equal(1, picker.ExportFolderCalls);
            Assert.False(vm.Export.CanExecute(picker)); Assert.Equal("書き出し中です。", vm.ExportDisabledReason);
            request.Complete(new EngineResult.SettingsReplace(SettingsResult(9, confirmed.Settings with { ExportDestinationPath = destination })));
            EngineCommand.SessionExport? export = null;
            while (export is null)
            {
                request = await engine.NextRequestAsync();
                if (request.Command is EngineCommand.SessionInspect) { request.Complete(new EngineResult.SessionInspect(inspection)); continue; }
                export = Assert.IsType<EngineCommand.SessionExport>(request.Command);
            }
            Assert.Equal(destination, export.Payload.DestinationPath);
            request.Complete(new EngineResult.SessionExport(new EngineExportResult(session, destination + @"\session")));
            request = await engine.NextRequestAsync(); request.Complete(new EngineResult.SessionInspect(inspection with { ExportPath = destination + @"\session" }));
            await execution; await SelectedInspectionRefreshIdle(store); await RenderAsync(dispatcher, clock);
            Assert.Equal(destination, store.State.ConfirmedSettings!.Settings.ExportDestinationPath);
        }
    }
}
