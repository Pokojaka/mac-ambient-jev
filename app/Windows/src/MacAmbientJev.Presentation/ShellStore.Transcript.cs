using MacAmbientJev.EngineClient;
using MacAmbientJev.Protocol;

namespace MacAmbientJev.Presentation;

public sealed partial class ShellStore
{
    private static readonly TimeSpan TailRefreshInterval = TimeSpan.FromMilliseconds(250);
    private long _selectionGeneration, _historyEpoch;
    private long? _tailLastStart;
    private bool _tailDirty, _tailWorkerScheduled;
    private Task? _tailTask;

    public Task SelectSessionAsync(string sessionID)
    {
        ArgumentException.ThrowIfNullOrEmpty(sessionID);
        return Post(() => SelectSession(sessionID, clearCommandError: true));
    }

    private void SelectSession(string? sessionID, bool clearCommandError, string? displayName = null, string? unavailableReason = null,
        bool isImported = false, bool startWatch = true)
    {
        if (_importDisplayNameSessionID is { } importedSessionID && sessionID != importedSessionID)
            _importDisplayNameSessionID = null;
        var current = _working.Transcript;
        if (current.SessionID == sessionID && current.DisplayName == displayName && current.IsImported == isImported &&
            current.UnavailableReason == unavailableReason && startWatch)
        {
            if (clearCommandError) _working = _working with { CommandError = null };
            return;
        }
        if (sessionID is not null && _working.Phase != ShellPhase.Running) { _working = _working with { CommandError = "エンジンが動作していません。" }; return; }
        _selectionGeneration = checked(_selectionGeneration + 1);
        _historyEpoch = checked(_historyEpoch + 1);
        _working = _working with { Transcript = new ShellTranscriptState
        {
            SessionID = sessionID, DisplayName = displayName, IsImported = isImported,
            UnavailableReason = unavailableReason,
            Follow = current.SessionID == sessionID ? current.Follow : true
        }, CommandError = clearCommandError ? null : _working.CommandError };
        _tailDirty = startWatch && sessionID is not null;
        if (_tailDirty) EnsureTailWorker();
    }

    public Task UserScrolledAsync() => Post(() =>
        _working = _working with { Transcript = _working.Transcript with { Follow = false } });

    public Task ReturnToLatestAsync() => Post(() =>
    {
        if (_working.Transcript.SessionID is null || _working.Phase != ShellPhase.Running)
        { _working = _working with { CommandError = "エンジン動作中に録音を選択してください。" }; return; }
        _historyEpoch = checked(_historyEpoch + 1);
        _working = _working with { Transcript = _working.Transcript with { Follow = true, NewUpdatesAvailable = false, ShowHistory = false, History = new(), HistoryStale = false }, CommandError = null };
        _tailDirty = true;
        EnsureTailWorker();
    });

    public Task<bool> ReadHistoryAsync(ShellPageMove move)
    {
        ValidateMove(move);
        string? sessionID = null;
        EngineID? requestedRevision = null;
        string? cursor = null;
        long generation = 0, epoch = 0;
        return RunRequestAsync(() =>
        {
            if (_working.Phase != ShellPhase.Running) { _working = _working with { CommandError = "エンジンが動作していません。" }; return null; }
            var transcript = _working.Transcript;
            if (transcript.SessionID is null) { _working = _working with { CommandError = "履歴を読むには録音を選択してください。" }; return null; }
            if (move != ShellPageMove.Reload)
            {
                var page = transcript.History.Current;
                if (transcript.HistoryStale || page is null || page.SessionID != transcript.SessionID)
                { _working = _working with { CommandError = "ページを移動する前に履歴を読み込み直してください。" }; return null; }
                requestedRevision = page.Revision;
                cursor = move == ShellPageMove.Next ? page.NextCursor : page.PreviousCursor;
                if (cursor is null)
                { _working = _working with { CommandError = move == ShellPageMove.Next ? "次の履歴ページはありません。" : "前の履歴ページはありません。" }; return null; }
            }
            sessionID = transcript.SessionID;
            generation = _selectionGeneration;
            epoch = _historyEpoch;
            return new EngineCommand.TranscriptRead(new EngineTranscriptReadPayload(sessionID, requestedRevision, cursor, EngineProtocolLimits.TranscriptReadMaxLimit));
        }, (command, result) =>
        {
            if (result is not EngineResult.TranscriptRead read) throw new InvalidOperationException("transcript.read returned an unexpected result type.");
            var page = read.Result;
            if (page.SessionID != sessionID) throw new InvalidOperationException("transcript.read returned a page for another session.");
            if (requestedRevision is EngineID revision && page.Revision != revision)
                throw new InvalidOperationException("transcript.read continuation returned another revision.");
            if (generation != _selectionGeneration || epoch != _historyEpoch) return;
            var transcript = _working.Transcript;
            _working = _working with { Transcript = transcript with
            {
                History = transcript.History.Apply(page, move),
                HistoryStale = move == ShellPageMove.Reload ? false : transcript.HistoryStale,
                ShowHistory = true,
                Follow = false
            }, CommandError = null };
        }, (name, exception, admission) =>
        {
            if (exception is EngineRequestException && (generation != _selectionGeneration || epoch != _historyEpoch))
            { RemovePending(name); return; }
            if (exception is EngineRequestException { Failure.Code: EngineErrorCode.StaleRevision })
                _working = _working with { Transcript = _working.Transcript with { HistoryStale = true } };
            HandleRequestFailure(name, exception, admission);
        });
    }

    public Task<bool> ListSessionsAsync(ShellPageMove move)
    {
        ValidateMove(move);
        string? cursor = null;
        return RunRequestAsync(() =>
        {
            if (_working.Phase != ShellPhase.Running) { _working = _working with { CommandError = "エンジンが動作していません。" }; return null; }
            if (move != ShellPageMove.Reload)
            {
                var page = _working.Sessions.Current;
                cursor = move == ShellPageMove.Next ? page?.NextCursor : page?.PreviousCursor;
                if (cursor is null)
                { _working = _working with { CommandError = move == ShellPageMove.Next ? "次の録音一覧ページはありません。" : "前の録音一覧ページはありません。" }; return null; }
            }
            return new EngineCommand.SessionList(new EngineSessionListPayload(cursor, EngineProtocolLimits.SessionListMaxLimit));
        }, (command, result) =>
        {
            if (result is not EngineResult.SessionList list) throw new InvalidOperationException("session.list returned an unexpected result type.");
            _sessionsListVersion++;
            _working = _working with { Sessions = _working.Sessions.Apply(list.Result, move), CommandError = null };
            if (move == ShellPageMove.Reload)
            {
                ResolveImportedDisplayName(list.Result);
                if (_working.SelectedFolderID is not null) RefreshSelectedInspection();
            }
        }, HandleRequestFailure);
    }

    private static void ValidateMove(ShellPageMove move)
    {
        if (move is not (ShellPageMove.Reload or ShellPageMove.Next or ShellPageMove.Previous))
            throw new ArgumentOutOfRangeException(nameof(move), move, "Unknown page move.");
    }

    private void ReduceRows(EngineRowsPayload payload)
    {
        var transcript = _working.Transcript;
        if (transcript.SessionID != payload.SessionID) return;
        if (!transcript.Follow) transcript = transcript with { NewUpdatesAvailable = true };
        if (payload.Kind == EngineRowsKind.ReloadRequired)
        {
            _historyEpoch = checked(_historyEpoch + 1);
            if (transcript.History.Pages.Length != 0 || _working.Pending.Contains(EngineCommandName.TranscriptRead))
                transcript = transcript with { HistoryStale = true };
        }
        _working = _working with { Transcript = transcript };
        _tailDirty = true;
        EnsureTailWorker();
    }

    private void EnsureTailWorker()
    {
        if (_stop.IsCancellationRequested || !_tailDirty || _tailWorkerScheduled ||
            _working.Transcript.SessionID is null || _working.Phase != ShellPhase.Running) return;
        _tailWorkerScheduled = true;
        _tailTask = Task.Run(TailWorkerAsync);
    }

    private async Task TailWorkerAsync()
    {
        try
        {
            while (true)
            {
                TimeSpan delay = TimeSpan.Zero;
                var eligible = false;
                await Post(() =>
                {
                    eligible = _tailDirty && _working.Transcript.SessionID is not null && _working.Phase == ShellPhase.Running;
                    if (!eligible || _tailLastStart is not long last) return;
                    var elapsed = _timeProvider.GetElapsedTime(last, _timeProvider.GetTimestamp());
                    if (elapsed < TailRefreshInterval) delay = TailRefreshInterval - elapsed;
                }).ConfigureAwait(false);
                if (!eligible) return;
                if (delay > TimeSpan.Zero) await Task.Delay(delay, _timeProvider, _stop.Token).ConfigureAwait(false);

                var admitted = false;
                string? sessionID = null;
                long generation = 0;
                await RunRequestAsync(() =>
                {
                    if (!_tailDirty || _working.Transcript.SessionID is null || _working.Phase != ShellPhase.Running) return null;
                    var timestamp = _timeProvider.GetTimestamp();
                    if (_tailLastStart is long previous && _timeProvider.GetElapsedTime(previous, timestamp) < TailRefreshInterval) return null;
                    _tailDirty = false;
                    _tailLastStart = timestamp;
                    generation = _selectionGeneration;
                    sessionID = _working.Transcript.SessionID;
                    admitted = true;
                    return new EngineCommand.TranscriptWatch(new EngineSessionPayload(sessionID));
                }, (command, result) =>
                {
                    if (result is not EngineResult.TranscriptWatch watch) throw new InvalidOperationException("transcript.watch returned an unexpected result type.");
                    var page = watch.Result;
                    if (page.SessionID != sessionID || page.NextCursor is not null || page.PreviousCursor is not null)
                        throw new InvalidOperationException("transcript.watch returned an invalid session or cursor.");
                    if (generation != _selectionGeneration || sessionID != _working.Transcript.SessionID) return;
                    _working = _working with { Transcript = _working.Transcript with { Tail = page } };
                }, (name, exception, admission) =>
                {
                    if (exception is EngineRequestException && generation != _selectionGeneration)
                    { RemovePending(name); return; }
                    HandleRequestFailure(name, exception, admission);
                }, clearCommandErrorOnAdmission: false).ConfigureAwait(false);
                if (!admitted) continue;
            }
        }
        catch (OperationCanceledException) when (_stop.IsCancellationRequested) { }
        catch (ObjectDisposedException) when (_stop.IsCancellationRequested) { }
        catch (Exception exception)
        {
            try { await Post(() => FailStore(exception)).ConfigureAwait(false); }
            catch (ObjectDisposedException) when (_stop.IsCancellationRequested) { }
        }
        finally
        {
            try
            {
                await Post(() =>
                {
                    _tailWorkerScheduled = false;
                    EnsureTailWorker();
                }).ConfigureAwait(false);
            }
            catch (ObjectDisposedException) when (_stop.IsCancellationRequested) { }
        }
    }
}
