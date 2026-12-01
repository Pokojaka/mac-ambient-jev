import Foundation
import Testing
import MacAmbientJevCore
import MacAmbientJevEngineProtocol
@testable import MacAmbientJevEngineHost
@testable import MacAmbientJevPipeline

@MainActor
@Suite(.timeLimit(.minutes(10))) struct EngineApplicationPreviousProfileFailureTests {
    @Test func changedProfileClearsPreviousPreparationFailureAndRetriesAutomatically() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let h = ApplicationHarness(root: root)
        h.start()
        try await h.hello()
        try await h.replaceSettings(try engineTestSettings(), expectedRevision: nil)
        await h.awaitModels()

        guard case let .recordingStart(started) = try await h.call(
            "recording.start", payload: "{\"source\":\"microphone\",\"device\":{\"kind\":\"default\"}}"
        ) else {
            Issue.record("recording.start did not return a session")
            return
        }
        try await #require(h.capture.session).appendSpeech(seconds: 2)
        try await h.call("recording.stop", payload: "{\"session_id\":\"\(started.sessionID)\"}")
        _ = try await h.waitForSession(status: .finalized)
        await h.app.core.processingCoordinator.waitUntilIdle()

        let failure = EngineAdapterError(
            code: .modelMissing, message: "profile B model is missing", recoveryAction: .prepareModels, details: []
        )
        h.inference.failPrepare(with: failure)
        try await h.replaceSettings(try engineTestSettings(decisions: true), expectedRevision: 1)
        await h.awaitModels()
        #expect(h.inference.calls.count("prepare") == 2)
        let failedState = try await h.state()
        #expect(failedState.presentation.preparationPhase == .failed)
        #expect(failedState.presentation.preparationStatusText == "準備できませんでした: \(failure.message)")

        // Returning to the previously working profile must discard profile B's failure and retry automatically.
        h.inference.failPrepare(with: nil)
        try await h.replaceSettings(try engineTestSettings(), expectedRevision: 2)
        await h.awaitModels()
        #expect(h.inference.calls.count("prepare") == 3)
        let recoveredState = try await h.state()
        // Idle resource release may run before the state is sampled.
        #expect(recoveredState.presentation.preparationPhase == .ready || recoveredState.presentation.preparationPhase == .idle)
        #expect(recoveredState.presentation.preparationStatusText == nil)

        do {
            let reply = try await h.call("session.reprocess", payload: "{\"session_id\":\"\(started.sessionID)\"}")
            guard case .sessionReprocess = reply else {
                Issue.record("reprocess returned an unexpected reply")
                return
            }
        } catch let error as CommandFailure {
            Issue.record("reprocess failed after restoring the working profile: \(error.failure.code.rawValue): \(error.failure.message)")
        }
        #expect(try await h.shutdown() == .shutdownRequested)
    }
}
