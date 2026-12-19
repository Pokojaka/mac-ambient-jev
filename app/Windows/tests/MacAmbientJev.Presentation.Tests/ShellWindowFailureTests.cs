using MacAmbientJev.EngineClient;
using MacAmbientJev.Presentation;
using MacAmbientJev.Protocol;
using Xunit;

namespace MacAmbientJev.Presentation.Tests;

public sealed class ShellWindowFailureTests
{
    [Theory]
    [InlineData(typeof(FileNotFoundException), "missing engine", "文字起こしエンジンが見つかりません。配布 ZIP をすべて展開し直してください。")]
    [InlineData(typeof(BadImageFormatException), "wrong architecture", "文字起こしエンジンを読み込めません。PC に合う配布 ZIP を展開し直してください。")]
    [InlineData(typeof(PlatformNotSupportedException), "unsupported PC", "この PC では文字起こしエンジンを起動できません。対応する x64 または ARM64 の Windows PC を使用してください。")]
    public void StartupFailuresUseTypedMessageAndRawDetails(Type exceptionType, string raw, string expected)
    {
        Exception exception = exceptionType switch
        {
            var type when type == typeof(FileNotFoundException) => new FileNotFoundException(raw),
            var type when type == typeof(BadImageFormatException) => new BadImageFormatException(raw),
            var type when type == typeof(PlatformNotSupportedException) => new PlatformNotSupportedException(raw),
            _ => throw new ArgumentOutOfRangeException(nameof(exceptionType))
        };
        var notice = ShellWindowFailure.Create(WindowFailureStage.EngineStartup, exception, null, false);
        Assert.Equal(ShellNoticeSeverity.Error, notice.Severity);
        Assert.Equal(expected, notice.Message);
        Assert.Equal(raw, notice.Details);
    }

    [Fact]
    public async Task ShutdownTimeoutUsesRawWaitAsyncMessage()
    {
        var pending = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously).Task;
        var exception = await Assert.ThrowsAsync<TimeoutException>(() => pending.WaitAsync(TimeSpan.Zero, TestContext.Current.CancellationToken));
        var notice = ShellWindowFailure.Create(WindowFailureStage.EngineShutdown, exception, null, false);
        Assert.Equal("終了処理に時間がかかっています。「待ち続ける」か「強制終了」を選んでください。", notice.Message);
        Assert.Equal(exception.Message, notice.Details);
    }

    [Fact]
    public void ShutdownClientFailureKeepsSnapshotDetails()
    {
        var failure = Failure("最終エラー");
        var snapshot = new EngineClientFailure("engine exited", 7, failure, new StderrSnapshot([], 0));
        var notice = ShellWindowFailure.Create(WindowFailureStage.EngineShutdown, new EngineClientFailedException(snapshot), snapshot, false);
        Assert.Equal("文字起こしエンジンとの接続が切れました。終了できない場合は「強制終了」を選んでください。", notice.Message);
        Assert.Contains("最終エラー", notice.Details!);
        Assert.Contains("内部メッセージ: engine exited", notice.Details);
        Assert.Contains("終了コード: 7", notice.Details);
    }

    [Fact]
    public void ShutdownRequestFailureUsesTypedMessageAndGuidance()
    {
        var failure = Failure("実行中の処理を安全に中断できませんでした");
        var notice = ShellWindowFailure.Create(WindowFailureStage.EngineShutdown, new EngineRequestException(failure), null, false);
        Assert.Equal("実行中の処理を安全に中断できませんでした" + Environment.NewLine + "終了できない場合は「強制終了」を選んでください。", notice.Message);
        Assert.Equal(failure.Message, notice.Details);
    }

    private static EngineFailure Failure(string message) =>
        new(EngineErrorCode.InternalError, message, EngineStage.Shutdown, null, null, EngineSeverity.Fatal, EngineRecoveryAction.Restart, [], []);
}
