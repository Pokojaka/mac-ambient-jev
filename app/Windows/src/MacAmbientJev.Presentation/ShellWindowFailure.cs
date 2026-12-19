using MacAmbientJev.EngineClient;
using MacAmbientJev.Protocol;

namespace MacAmbientJev.Presentation;

public enum WindowFailureStage { Other, EngineStartup, EngineShutdown }

public static class ShellWindowFailure
{
    public static ShellNotice Create(WindowFailureStage stage, Exception exception, EngineClientFailure? snapshot, bool includeExceptionDiagnostics)
    {
        var message = stage switch
        {
            WindowFailureStage.Other => exception.Message,
            WindowFailureStage.EngineStartup => exception switch
            {
                FileNotFoundException => "文字起こしエンジンが見つかりません。配布 ZIP をすべて展開し直してください。",
                BadImageFormatException => "文字起こしエンジンを読み込めません。PC に合う配布 ZIP を展開し直してください。",
                PlatformNotSupportedException => "この PC では文字起こしエンジンを起動できません。対応する x64 または ARM64 の Windows PC を使用してください。",
                EngineClientFailedException => "文字起こしエンジンに接続できませんでした。アプリを終了して起動し直してください。",
                _ => "文字起こしエンジンを起動できませんでした。配布 ZIP を展開し直してください。"
            },
            WindowFailureStage.EngineShutdown => exception switch
            {
                TimeoutException => "終了処理に時間がかかっています。「待ち続ける」か「強制終了」を選んでください。",
                EngineClientFailedException => "文字起こしエンジンとの接続が切れました。終了できない場合は「強制終了」を選んでください。",
                EngineRequestException { Failure.Stage: EngineStage.Shutdown } request => request.Failure.Message + Environment.NewLine + "終了できない場合は「強制終了」を選んでください。",
                _ => "終了処理に失敗しました。もう一度アプリを閉じてください。"
            },
            _ => throw new ArgumentOutOfRangeException(nameof(stage))
        };
        var details = new List<string>();
        if (snapshot is not null)
        {
            if (stage == WindowFailureStage.Other && exception is not EngineClientFailedException) details.Add(snapshot.Message);
            if (snapshot.LastEngineError is { } engineError) details.Add(engineError.Message);
            details.Add(ShellFailureDetails.ForEngine(snapshot));
        }
        if (includeExceptionDiagnostics)
        {
            var diagnostic = exception.GetType().Name + ": " + exception.Message;
            if (exception.StackTrace is { Length: > 0 } stack) diagnostic += Environment.NewLine + stack;
            details.Add(diagnostic);
        }
        else if (stage is WindowFailureStage.EngineStartup or WindowFailureStage.EngineShutdown &&
            !(exception is EngineClientFailedException && snapshot is not null)) details.Add(exception.Message);
        return new ShellNotice(ShellNoticeSeverity.Error, message,
            details.Count == 0 ? null : string.Join(Environment.NewLine, details));
    }
}
