namespace MacAmbientJev.Protocol;

/// <summary>The bounds of the wire protocol. The Swift engine states the same values in
/// <c>EngineProtocolLimits</c>; both sides are tested against <c>engine-limits.json</c>.</summary>
public static class EngineProtocolLimits
{
    /// <summary>Largest <c>threads</c> and <c>maximum_threads</c> value.</summary>
    public const int MaxThreads = 4;

    /// <summary>Largest <c>limit</c> of <c>session.list</c>, and the most sessions in one page.</summary>
    public const int SessionListMaxLimit = 100;

    /// <summary>Largest <c>limit</c> of <c>transcript.read</c>, and the most rows in one page.</summary>
    public const int TranscriptReadMaxLimit = 200;

    /// <summary>The most operations in <c>state.queue</c>.</summary>
    public const int StateQueueMaxEntries = 16;
}
