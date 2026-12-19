using System.Collections.ObjectModel;
using System.Globalization;
using System.Linq;
using System.Text;
using MacAmbientJev.EngineClient;
using MacAmbientJev.Protocol;

namespace MacAmbientJev.Presentation;

public enum ShellNoticeSeverity { Warning, Error }
public sealed record ShellNotice(ShellNoticeSeverity Severity, string Message, string? Details)
{
    internal const string EngineStoppedReason = "文字起こしエンジンが停止しました。アプリを終了して起動し直してください。";
}
public enum ShellStatusTone { Neutral, Recording, Warning, Error, Busy }
public sealed record ShellStatusItem(ShellStatusTone Tone, string Text);

public static class ShellFailureDetails
{
    public static string ForEngine(EngineClientFailure failure)
    {
        var parts = new List<string>
        {
            "内部メッセージ: " + failure.Message,
            "終了コード: " + (failure.ExitCode?.ToString(CultureInfo.InvariantCulture) ?? "未確定")
        };
        var stderr = Encoding.UTF8.GetString(failure.Stderr.Bytes);
        if (stderr.Length != 0) parts.Add("標準エラー出力: " + stderr);
        if (failure.Stderr.DiscardedBytes != 0)
            parts.Add("標準エラー出力の破棄バイト数: " + failure.Stderr.DiscardedBytes.ToString(CultureInfo.InvariantCulture));
        if (failure.Details is { } details) parts.Add(details);
        return string.Join(Environment.NewLine, parts);
    }
}

public sealed record ShellTranscriptRowViewModel(string RowID, string Text, string TimeText, string WaitingText)
{
    public string AccessibleName => WaitingText.Length == 0 ? $"{TimeText}、{Text}" : $"{TimeText}、{Text}、{WaitingText}";
    public string TimeAccessibleName => $"時刻 {TimeText}、詳細を表示";
}

public sealed partial class LiveViewModel
{
    private const string ImportInProgressText = "音声ファイルの読み込み中です。";
    private readonly ObservableCollection<ShellTranscriptRowViewModel> _rows = new();
    private readonly ReadOnlyObservableCollection<ShellTranscriptRowViewModel> _readOnlyRows;
    private EngineTranscriptPage? _lastPage;
    private bool _hasLastPage;

    private void InitializeDisplay()
    {
        Context.Refreshed += ReconcileDisplay;
        ReconcileDisplay(this, EventArgs.Empty);
    }

    public ReadOnlyObservableCollection<ShellTranscriptRowViewModel> Rows => _readOnlyRows;
    public Task<RowDetailsRead> ReadRowDetailsAsync(string rowID) => Context.Store.ReadRowDetailsAsync(rowID);
    public bool IsEmpty => Snapshot.Transcript.DisplayedPage is not { Rows.Length: > 0 };
    public bool IsLoadingTranscript
    {
        get
        {
            var transcript = Snapshot.Transcript;
            return transcript.SessionID is not null && !transcript.ShowHistory && transcript.Tail is null &&
                Snapshot.IsPending(EngineCommandName.TranscriptWatch);
        }
    }
    public bool IsFollowing => Snapshot.Transcript.Follow;
    public bool IsShowingHistory => Snapshot.Transcript.ShowHistory;
    public bool ShowsReadFromStart => !Snapshot.Transcript.ShowHistory || Snapshot.Transcript.HistoryStale;
    public bool HasNewUpdates => Snapshot.Transcript.NewUpdatesAvailable;
    public IReadOnlyList<ShellNotice> Notices
    {
        get
        {
            var state = Snapshot;
            var presentation = state.Engine?.Presentation;
            var notices = new List<ShellNotice>();
            if (presentation?.SilenceWarningText is { } silenceWarning)
                notices.Add(new ShellNotice(ShellNoticeSeverity.Warning, silenceWarning, null));
            if (presentation?.AudioGapText is { } audioGap)
                notices.Add(new ShellNotice(ShellNoticeSeverity.Warning, audioGap, null));
            if (presentation is not null)
                foreach (var failureNotice in presentation.LiveFailureNotices)
                    notices.Add(new ShellNotice(ShellNoticeSeverity.Error, failureNotice, null));
            if (presentation?.PreparationPhase == EnginePreparationPhase.Failed)
                notices.Add(new ShellNotice(ShellNoticeSeverity.Error, presentation.PreparationStatusText!, null));
            if (state.LastError is { } lastError)
            {
                var severity = lastError.Severity switch
                {
                    EngineSeverity.Warning => ShellNoticeSeverity.Warning,
                    EngineSeverity.Error or EngineSeverity.Fatal => ShellNoticeSeverity.Error,
                    _ => throw new InvalidOperationException($"Unknown engine failure severity: {lastError.Severity}.")
                };
                notices.Add(new ShellNotice(severity, lastError.Message, null));
            }

            var messages = new List<string>();
            if (state.StoreFailure is not null) messages.Add(state.StoreFailure);
            if (state.CommandError is not null) messages.Add(state.CommandError);
            if (state.EngineFailure is { } failure)
            {
                messages.Add("文字起こしエンジンが停止しました");
                if (failure.LastEngineError is { } engineError) messages.Add(engineError.Message);
            }
            if (state.Phase == ShellPhase.EngineFailed) messages.Add("アプリを終了して起動し直してください");
            if (messages.Count != 0)
            {
                var details = new List<string>();
                if (state.StoreFailureDetails is { } storeDetails) details.Add(storeDetails);
                if (state.EngineFailure is { } engineFailure) details.Add(ShellFailureDetails.ForEngine(engineFailure));
                notices.Add(new ShellNotice(ShellNoticeSeverity.Error, string.Join(Environment.NewLine, messages),
                    details.Count == 0 ? null : string.Join(Environment.NewLine, details)));
            }
            return notices;
        }
    }
    public IReadOnlyList<ShellStatusItem> StatusItems
    {
        get
        {
            var state = Snapshot;
            if (state.Phase == ShellPhase.EngineFailed) return [];
            var presentation = state.Engine?.Presentation;
            var items = new List<ShellStatusItem>();
            if (presentation is { } enginePresentation)
            {
                var tone = enginePresentation.RecordingTone switch
                {
                    EngineRecordingTone.Neutral => ShellStatusTone.Neutral,
                    EngineRecordingTone.Recording => ShellStatusTone.Recording,
                    EngineRecordingTone.Warning => ShellStatusTone.Warning,
                    EngineRecordingTone.Error => ShellStatusTone.Error,
                    _ => throw new InvalidOperationException($"Unknown engine recording tone: {enginePresentation.RecordingTone}.")
                };
                items.Add(new ShellStatusItem(tone, enginePresentation.RecordingStatusText));
                if (enginePresentation.PreparationPhase == EnginePreparationPhase.Preparing)
                    items.Add(new ShellStatusItem(ShellStatusTone.Busy, enginePresentation.PreparationStatusText!));
                if (enginePresentation.RecoveryStatusText is { } recoveryStatus)
                    items.Add(new ShellStatusItem(ShellStatusTone.Neutral, recoveryStatus));
                if (enginePresentation.ProcessingStatusText is { } processingStatus)
                    items.Add(new ShellStatusItem(ShellStatusTone.Neutral, processingStatus));
            }
            if (state.Engine?.Recording is null && StartDisabledReason is { } startDisabledReason)
                items.Add(new ShellStatusItem(ShellStatusTone.Neutral, startDisabledReason));
            if (state.IsPending(EngineCommandName.SessionImport))
                items.Add(new ShellStatusItem(ShellStatusTone.Busy, ImportInProgressText));

            var seen = new HashSet<string>(StringComparer.Ordinal);
            foreach (var notice in Notices)
                foreach (var line in notice.Message.Replace("\r\n", "\n").Split('\n'))
                    seen.Add(line);
            var unique = new List<ShellStatusItem>();
            foreach (var item in items)
                if (seen.Add(item.Text)) unique.Add(item);
            return unique.ToArray();
        }
    }
    public string? TranscriptDisplayText => Snapshot.Transcript.DisplayName is { } name ? "表示中の録音: " + name : null;
    public string? BadgeText
    {
        get
        {
            var state = Snapshot;
            var transcript = state.Transcript;
            if (transcript.IsImported && state.Engine?.Queue.Any(operation => operation.SessionID == transcript.SessionID) == true)
                return state.Phase == ShellPhase.EngineFailed
                    ? (transcript.ShowHistory ? "過去のページを表示中" : null)
                    : "読み込んだ音声を処理中";
            if (transcript.ShowHistory) return "過去のページを表示中";
            if (transcript.DisplayName is not null)
                return transcript.Tail is { Rows.Length: > 0 } ? "保存済み文字起こしを表示中" : null;
            if (state.Phase == ShellPhase.EngineFailed) return null;
            return state.Engine?.Screen switch
            {
                null or EngineScreen.Idle or EngineScreen.Live or EngineScreen.Complete => null,
                EngineScreen.Processing => "残りを処理中",
                var screen => throw new InvalidOperationException($"Unknown engine screen: {screen}.")
            };
        }
    }
    public string RefreshDevicesLabel => "デバイスを更新";

    public string? StartDisabledReason
    {
        get
        {
            var state = Context.Store.State;
            if (state.Phase == ShellPhase.EngineFailed) return ShellNotice.EngineStoppedReason;
            if (state.Engine?.Recording is not null || StartRecording.CanExecute(null)) return null;
            if (_selectedSource is not EngineSource source) return "音声ソースを選択してください";
            if (state.Capabilities is { } capabilities && !capabilities.Sources.Contains(source)) return "この音声ソースは利用できません";
            if (StartRecording.Execution is { IsCompleted: false } || state.IsPending(EngineCommandName.RecordingStart))
                return "録音を開始しています";
            if (state.IsPending(EngineCommandName.RecordingStop) || state.IsPending(EngineCommandName.DevicesList) ||
                state.IsPending(EngineCommandName.SettingsReplace)) return "処理中です";
            if (state.Capabilities is null) return "音声ソースを確認できません";
            if (_selectedDevice is null) return "デバイスを選択してください";
            if (_selectedDevice is EngineDevice.Id id &&
                (state.DevicesFor(source)?.Devices is not { } devices ||
                    !devices.Any(endpoint => endpoint.ID == id.ID))) return "選択したデバイスは利用できません";
            if (RecordingStartBlocker(state) is { } blocker) return blocker;
            return EngineReadinessReason(state);
        }
    }

    private static string? RecordingStartBlocker(ShellState state) =>
        state.IsPending(EngineCommandName.SessionImport)
            ? "音声ファイルを読み込んでいるため録音を開始できません"
            : state.Engine?.Presentation.RecordingStartDisabledReason;

    private void ReconcileDisplay(object? sender, EventArgs args)
    {
        var page = Snapshot.Transcript.DisplayedPage;
        if (_hasLastPage && ReferenceEquals(page, _lastPage)) return;
        var source = page is null ? Array.Empty<EngineTranscriptRow>() : page.Rows;
        var projected = new ShellTranscriptRowViewModel[source.Length];
        for (var i = 0; i < source.Length; i++)
        {
            var row = source[i];
            projected[i] = new ShellTranscriptRowViewModel(row.RowID, row.Text,
                string.Format(CultureInfo.InvariantCulture, "{0:00}:{1:00}", row.StartMS / 60_000, row.StartMS / 1_000 % 60),
                row.ClauseState == EngineClauseState.AwaitingNextSegment ? "発話文の続き待ち" : string.Empty);
        }

        var projectedRowIDs = projected.Select(row => row.RowID).ToHashSet(StringComparer.Ordinal);
        for (var i = _rows.Count - 1; i >= 0; i--)
            if (!projectedRowIDs.Contains(_rows[i].RowID)) _rows.RemoveAt(i);

        for (var i = 0; i < projected.Length; i++)
        {
            var wanted = projected[i];
            if (i < _rows.Count && _rows[i].RowID == wanted.RowID)
            {
                if (_rows[i] != wanted) _rows[i] = wanted;
                continue;
            }
            var found = -1;
            for (var j = i + 1; j < _rows.Count; j++)
                if (_rows[j].RowID == wanted.RowID) { found = j; break; }
            if (found < 0) _rows.Insert(i, wanted);
            else
            {
                _rows.Move(found, i);
                if (_rows[i] != wanted) _rows[i] = wanted;
            }
        }
        _lastPage = page;
        _hasLastPage = true;
    }

    private static string EngineReadinessReason(ShellState state)
    {
        var engine = state.Engine;
        if (state.Phase != ShellPhase.Running || engine is null) return "エンジンの準備ができていません";
        var presentation = engine.Presentation;
        if (presentation.PreparationPhase is EnginePreparationPhase.Preparing or EnginePreparationPhase.Failed)
            return presentation.PreparationStatusText ??
                throw new InvalidOperationException("Preparation status text is required for this preparation phase.");
        return engine.Setup switch
        {
            EngineSetupStatus.SettingsRequired => "設定が必要です",
            EngineSetupStatus.ModelsRequired => "モデルの準備が必要です",
            EngineSetupStatus.Ready => presentation.RecordingStatusText,
            _ => throw new InvalidOperationException($"Unknown engine setup status: {engine.Setup}.")
        };
    }
}
