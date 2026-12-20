import Foundation

/// The bounds of the wire protocol. The same values are declared in the C# `EngineProtocolLimits`;
/// both sides are tested against `Tests/MacAmbientJevEngineProtocolTests/Fixtures/engine-limits.json`.
public enum EngineProtocolLimits {
    /// Largest `threads` and `maximum_threads` value.
    public static let maxThreads = 4
    /// Largest `limit` of `session.list`, and the most sessions in one page.
    public static let sessionListMaxLimit = 100
    /// Largest `limit` of `transcript.read`, and the most rows in one page.
    public static let transcriptReadMaxLimit = 200
    /// The most operations in `EngineState.queue`.
    public static let stateQueueMaxEntries = 16
}
