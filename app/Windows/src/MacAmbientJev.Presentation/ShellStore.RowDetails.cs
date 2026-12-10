using MacAmbientJev.EngineClient;
using MacAmbientJev.Protocol;

namespace MacAmbientJev.Presentation;
public abstract record RowDetailsRead
{
    private RowDetailsRead() { }

    public sealed record Read(string ClauseStateText) : RowDetailsRead;
    public sealed record Superseded() : RowDetailsRead;
    public sealed record Failed() : RowDetailsRead;
}
public sealed partial class ShellStore
{
    public async Task<RowDetailsRead> ReadRowDetailsAsync(string rowID)
    {
        EngineTranscriptRowDetailsPayload? payload = null;
        long generation = 0;
        RowDetailsRead outcome = new RowDetailsRead.Failed();
        bool IsCurrent()
        {
            if (payload is null || generation != _selectionGeneration) return false;
            var transcript = _working.Transcript;
            var tail = transcript.Tail;
            return transcript.SessionID == payload.SessionID && tail is not null && tail.SessionID == payload.SessionID &&
                tail.Revision == payload.Revision && Array.Exists(tail.Rows, row => row.RowID == payload.RowID);
        }
        await RunRequestAsync(() =>
        {
            if (_working.Phase != ShellPhase.Running) { _working = _working with { CommandError = "エンジンが動作していません。" }; return null; }
            if (_working.Pending.Contains(EngineCommandName.TranscriptRowDetails)) { outcome = new RowDetailsRead.Superseded(); return null; }
            var transcript = _working.Transcript;
            var tail = transcript.Tail;
            if (tail is null || transcript.SessionID != tail.SessionID || !Array.Exists(tail.Rows, row => row.RowID == rowID))
            { outcome = new RowDetailsRead.Superseded(); return null; }
            generation = _selectionGeneration;
            payload = new EngineTranscriptRowDetailsPayload(tail.SessionID, tail.Revision, rowID);
            return new EngineCommand.TranscriptRowDetails(payload);
        }, (command, result) =>
        {
            var request = payload!;
            if (result is not EngineResult.TranscriptRowDetails details || details.Result.SessionID != request.SessionID ||
                details.Result.Revision != request.Revision || details.Result.RowID != request.RowID)
                throw new InvalidOperationException("transcript.row_details returned an unexpected result, session, revision, or row.");
            if (!IsCurrent()) { outcome = new RowDetailsRead.Superseded(); return; }
            _working = _working with { CommandError = null };
            outcome = new RowDetailsRead.Read(details.Result.ClauseStateText);
        }, (name, exception, admission) =>
        {
            if (exception is EngineRequestException failed && (failed.Failure.Code == EngineErrorCode.StaleRevision || !IsCurrent()))
            { RemovePending(name); outcome = new RowDetailsRead.Superseded(); return; }
            HandleRequestFailure(name, exception, admission);
        }, clearCommandErrorOnAdmission: false).ConfigureAwait(false);
        return outcome;
    }
}
