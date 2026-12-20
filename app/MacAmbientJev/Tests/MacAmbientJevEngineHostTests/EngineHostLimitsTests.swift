import Foundation
import MacAmbientJevEngineProtocol
import MacAmbientJevTestSupport
import Testing
@testable import MacAmbientJevEngineHost

/// The host's limits equal `EngineProtocolTests/Fixtures/engine-limits.json`, which the C# client tests also read.
struct EngineHostLimitsTests {
    @Test func admissionLimitsEqualTheSharedFixture() throws {
        let fixture = try EngineLimitsFixture.load()
        let production = EngineAdmissionLimits.production
        #expect(production.maxAdmittedRequests == fixture.engineMaxAdmittedRequests, "engine_max_admitted_requests")
        #expect(production.reservedControlRequests == fixture.engineReservedControlRequests, "engine_reserved_control_requests")
        #expect(
            production.maxAdmittedRequests - production.reservedControlRequests == fixture.clientOrdinaryPending,
            "client_ordinary_pending"
        )
    }

    @MainActor @Test func pageLimitsEqualTheSharedFixture() throws {
        let fixture = try EngineLimitsFixture.load()
        #expect(EngineApplicationCore.transcriptPageLimit == fixture.transcriptReadMaxLimit, "transcript_read_max_limit")
        #expect(EngineProtocolLimits.sessionListMaxLimit == fixture.sessionListMaxLimit, "session_list_max_limit")
        #expect(EngineApplicationCore.queueLimit == fixture.stateQueueMaxEntries, "state_queue_max_entries")
    }

    @Test func engineShutdownPauseIsShorterThanTheShellCloseWait() throws {
        let fixture = try EngineLimitsFixture.load()
        #expect(
            EngineApplicationConfiguration.productionShutdownPauseTimeout == .seconds(fixture.enginePauseSeconds),
            "engine_pause_seconds"
        )
        #expect(
            fixture.enginePauseSeconds < fixture.shellCloseWaitSeconds,
            "the engine's shutdown pause must be shorter than the shell's close wait"
        )
    }
}
