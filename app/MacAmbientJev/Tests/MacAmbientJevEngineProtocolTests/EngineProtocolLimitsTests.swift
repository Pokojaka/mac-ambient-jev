import Foundation
import MacAmbientJevEngineProtocol
import MacAmbientJevTestSupport
import Testing

/// The protocol limits are declared once in `Fixtures/engine-limits.json`; the C# tests read the same file.
struct EngineProtocolLimitsTests {
    @Test func constantsEqualTheSharedFixture() throws {
        let fixture = try EngineLimitsFixture.load()
        #expect(EngineProtocolLimits.maxThreads == fixture.maxThreads, "max_threads")
        #expect(EngineProtocolLimits.sessionListMaxLimit == fixture.sessionListMaxLimit, "session_list_max_limit")
        #expect(EngineProtocolLimits.transcriptReadMaxLimit == fixture.transcriptReadMaxLimit, "transcript_read_max_limit")
        #expect(EngineProtocolLimits.stateQueueMaxEntries == fixture.stateQueueMaxEntries, "state_queue_max_entries")
        #expect(EngineJSONValidator.maxLineBytes == fixture.maxLineBytes, "max_line_bytes")
        #expect(EngineLineFramer.maxLineBytes == fixture.maxLineBytes, "max_line_bytes (framer)")
        #expect(EngineCodec.maxRowBytes == fixture.maxRowBytes, "max_row_bytes")
    }

    @Test func commandPayloadsAcceptExactlyTheFixtureLimits() throws {
        let fixture = try EngineLimitsFixture.load()
        _ = try EngineSessionListPayload(cursor: nil, limit: fixture.sessionListMaxLimit)
        #expect(throws: (any Error).self) {
            try EngineSessionListPayload(cursor: nil, limit: fixture.sessionListMaxLimit + 1)
        }
        _ = try EngineTranscriptReadPayload(
            sessionID: "s", revision: nil, cursor: nil, limit: fixture.transcriptReadMaxLimit
        )
        #expect(throws: (any Error).self) {
            try EngineTranscriptReadPayload(
                sessionID: "s", revision: nil, cursor: nil, limit: fixture.transcriptReadMaxLimit + 1
            )
        }
    }
}
