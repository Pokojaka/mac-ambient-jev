import Foundation
import Testing
import MacAmbientJevEngineProtocol
@testable import MacAmbientJevPipeline
@testable import MacAmbientJevEngineHost

@MainActor
@Test
func completionRegistryRoutesSameSessionAndKindByRequestUUID() async throws {
    let registry = EngineCompletionRegistry()
    let sessionID = UUID()
    let firstRequestID = UUID()
    let secondRequestID = UUID()
    registry.register(requestID: firstRequestID)
    registry.register(requestID: secondRequestID)
    let result = SessionProcessingResult.completed(
        metrics: nil, noSpeech: false, replacementGeneration: .notOpened
    )

    registry.finished(
        ProcessingQueueItemSummary(
            requestID: secondRequestID, sessionID: sessionID, kind: .processing, holdReason: nil
        ),
        result: result,
        isShutdownCancellation: false
    )
    if case .completed = try await registry.wait(requestID: secondRequestID) {} else {
        Issue.record("the second request did not receive its own completion")
    }

    registry.finished(
        ProcessingQueueItemSummary(
            requestID: firstRequestID, sessionID: sessionID, kind: .processing, holdReason: nil
        ),
        result: result,
        isShutdownCancellation: false
    )
    if case .completed = try await registry.wait(requestID: firstRequestID) {} else {
        Issue.record("the first request did not receive its own completion")
    }
}
