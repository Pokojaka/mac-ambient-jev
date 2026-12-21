using MacAmbientJev.Protocol;

namespace MacAmbientJev.EngineClient;

/// <summary>Represents the redirected standard streams and lifetime of an engine child process.</summary>
public interface IEngineChild : IDisposable
{
    Stream StandardInput { get; }
    Stream StandardOutput { get; }
    Stream StandardError { get; }
    Task<int> Exit { get; }
    void Kill();
}

/// <summary>Receives engine lifecycle and stderr notifications from arbitrary threads; implementations must not throw.</summary>
public interface IEngineObserver
{
    void EngineStarted(string enginePath, int processId);
    void EngineStderrLine(string line);
    void EngineExited(int exitCode);
    void ClientFailed(EngineClientFailure failure);
}

/// <summary>Exposes correlated request results and a coalesced output inbox; lifetime ownership stays with the caller.</summary>
public interface IEngineClient
{
    Task<EngineResult> Hello { get; }
    Task<EngineResult> SendAsync(EngineCommand command);
    IReadOnlyList<EngineOutput> DrainEvents();
    Task WaitForEventsAsync(CancellationToken cancellationToken);
    Task<EngineClientState> Completion { get; }
    EngineClientState State { get; }
    EngineClientFailure? Failure { get; }
}

public enum EngineClientState
{
    Running,
    Closing,
    Closed,
    Failed
}

public enum EngineExitKind
{
    RequestedShutdownOrEof,
    Startup,
    Protocol,
    Input,
    Output,
    Shutdown,
    FatalCapture,
    Unknown
}

public static class EngineExitCodes
{
    public static EngineExitKind Classify(int exitCode) => exitCode switch
    {
        0 => EngineExitKind.RequestedShutdownOrEof,
        2 => EngineExitKind.Startup,
        3 => EngineExitKind.Protocol,
        4 => EngineExitKind.Input,
        5 => EngineExitKind.Output,
        6 => EngineExitKind.Shutdown,
        7 => EngineExitKind.FatalCapture,
        _ => EngineExitKind.Unknown
    };
}

/// <summary>Bounds ordinary pending requests and queued outbound bytes; one stop and one shutdown control may be pending separately, for a total pending capacity of <see cref="OrdinaryPending"/> + <see cref="ReservedControlPending"/>.</summary>
public sealed record EngineClientLimits(int OrdinaryPending, int OutgoingBytes)
{
    /// <summary>The engine admits 16 requests and keeps 2 for stop and shutdown, so 14 are ordinary.</summary>
    public const int MaxOrdinaryPending = 14;

    /// <summary>The pending slots kept for the one stop and the one shutdown control.</summary>
    public const int ReservedControlPending = 2;

    /// <summary>The most encoded request bytes waiting for the engine's stdin.</summary>
    public const int MaxOutgoingBytes = 4 * 1024 * 1024;

    public static EngineClientLimits Production { get; } = new(MaxOrdinaryPending, MaxOutgoingBytes);

    internal void Validate()
    {
        if (OrdinaryPending is < 1 or > MaxOrdinaryPending)
        {
            throw new ArgumentOutOfRangeException(nameof(OrdinaryPending));
        }

        if (OutgoingBytes is < 1 or > MaxOutgoingBytes)
        {
            throw new ArgumentOutOfRangeException(nameof(OutgoingBytes));
        }
    }
}

public sealed record StderrSnapshot(byte[] Bytes, long DiscardedBytes);

public sealed record EngineClientFailure(
    string Message,
    int? ExitCode,
    EngineFailure? LastEngineError,
    StderrSnapshot Stderr)
{
    public string? Details { get; init; }
}

public sealed class EngineClientFailedException : Exception
{
    public EngineClientFailure Failure { get; }

    public EngineClientFailedException(EngineClientFailure failure) : base(failure.Message)
    {
        Failure = failure;
    }
}

public sealed class EngineRequestException : Exception
{
    public EngineFailure Failure { get; }

    public EngineRequestException(EngineFailure failure) : base(failure.Message)
    {
        Failure = failure;
    }
}

public sealed class EngineClientOverloadedException : InvalidOperationException
{
    public EngineClientOverloadedException(string message) : base(message) { }
}
