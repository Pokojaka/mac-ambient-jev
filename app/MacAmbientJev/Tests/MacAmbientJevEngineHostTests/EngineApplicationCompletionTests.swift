import Foundation
import Testing
import MacAmbientJevCore
@testable import MacAmbientJevEngineHost
import MacAmbientJevEngineProtocol
@testable import MacAmbientJevPipeline
import MacAmbientJevTestSupport

private actor RPCCompletionProbe {
    private var returned = false
    func markReturned() { returned = true }
    func hasReturned() -> Bool { returned }
}

private protocol ASRGate: Sendable {
    func suspend() async throws
}

private actor UncancellableGate: ASRGate {
    private var pending = true
    private var entered = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    private let changes = ChangeSignal()

    func suspend() async throws {
        guard pending else { return }
        pending = false
        entered = true
        changes.signal()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if released { continuation.resume() }
            else { self.continuation = continuation }
        }
    }

    func waitUntilEntered() async throws {
        try await changes.wait("uncancellable inference gate entry") { entered }
    }

    func release() {
        guard !released else { preconditionFailure("uncancellable gate released more than once") }
        released = true
        continuation?.resume()
        continuation = nil
    }

}

private struct GatedASR: ASREngine {
    let gate: any ASRGate
    let calls: CallCounter
    let holdCall: Int
    let provenance = RunProvenance(engine: "gated-asr", model: nil, version: "test", configuration: [:])

    func prepare() async throws {}

    func transcribe(_ input: ASRAudioInput) async throws -> ASRResult {
        calls.increment("asr")
        if calls.count("asr") == holdCall { try await gate.suspend() }
        return ASRResult(text: "日本語のテストです。", detectedLanguage: "ja")
    }

    func unload() async {
        calls.increment("asr.unload")
    }
}

private struct FinalVAD: SessionVADSegmenter {
    let provenance = RunProvenance(engine: "gated-final-vad", model: nil, version: "test", configuration: [:])

    func segment(reader: any TimelineAudioReading, runID: String) async throws -> [SegmentReference] {
        [SegmentReference(segmentationRunID: runID, segmentID: "first", speechRanges: [0..<16_000]),
         SegmentReference(segmentationRunID: runID, segmentID: "second", speechRanges: [16_000..<32_000])]
    }
}

private final class GatedInferenceProvider: EngineInferenceProviding, @unchecked Sendable {
    let base = FakeInferenceProvider()
    let gate: any ASRGate
    let holdCall: Int

    init(gate: any ASRGate, holdCall: Int) {
        self.gate = gate
        self.holdCall = holdCall
    }

    func prepare(settings: EngineSettings, onProgress: @escaping @Sendable (EngineModelProgress) -> Void) async throws {
        try await base.prepare(settings: settings, onProgress: onProgress)
    }

    func decisionUsage() async throws -> DecisionUsageSnapshot { try await base.decisionUsage() }
    func inspectClauseTagger() async throws -> ClauseTaggerModelIdentity { try await base.inspectClauseTagger() }

    func makeInference(settings: EngineSettings) throws -> EngineInference {
        let standard = try base.makeInference(settings: settings)
        return EngineInference(engines: SessionProcessingEngines(
            asr: GatedASR(gate: gate, calls: base.calls, holdCall: holdCall),
            sessionVAD: FinalVAD()
        ), contentPriority: standard.contentPriority, timelineBuilder: standard.timelineBuilder,
        makeLiveVADSession: standard.makeLiveVADSession)
    }
}

@MainActor @Suite struct EngineApplicationCompletionTests {
    @Test
    fileprivate func completionRegistryUsesRequestIdentityAndKeepsThermalWaiters() async throws {
        let registry = EngineCompletionRegistry()
        let sessionID = UUID()
        var admission = SessionProcessingQueue()
        let admitted = admission.enqueueAdmittedReplacement(sessionID: sessionID)
        let admittedRequestID = try #require(admitted)
        let firstRequest = try #require(admission.pending.first)
        #expect(firstRequest.requestID == admittedRequestID)
        let secondRequest = PendingProcessing.finalize(
            requestID: UUID(), sessionID: UUID(), metadataPolicy: .reject
        )
        let pausedRequest = PendingProcessing.finalize(sessionID: UUID(), metadataPolicy: .reject)
        registry.register(requestID: firstRequest.requestID, terminalReplyClaim: {})
        registry.register(requestID: secondRequest.requestID, terminalReplyClaim: {})
        registry.register(requestID: pausedRequest.requestID, terminalReplyClaim: {})
        let heldItem = ProcessingQueueItemSummary(
            requestID: firstRequest.requestID, sessionID: sessionID, kind: .replacement,
            holdReason: .inference(.thermal)
        )
        let secondItem = ProcessingQueueItemSummary(
            requestID: secondRequest.requestID, sessionID: secondRequest.sessionID, kind: .finalization, holdReason: nil
        )
        let pausedItem = ProcessingQueueItemSummary(
            requestID: pausedRequest.requestID, sessionID: pausedRequest.sessionID, kind: .finalization,
            holdReason: .paused
        )
        let probe = RPCCompletionProbe()
        let first = Task {
            let outcome = try await registry.wait(requestID: firstRequest.requestID)
            await probe.markReturned()
            return outcome
        }
        await Task.yield()
        registry.finished(
            heldItem,
            result: .paused(
                metrics: nil, message: "held", reason: .thermal,
                replacementGeneration: .notOpened
            ),
            isShutdownCancellation: false
        )
        for _ in 0..<20 { await Task.yield() }
        #expect(!(await probe.hasReturned()))

        let paused = Task { try await registry.wait(requestID: pausedRequest.requestID) }
        await Task.yield()
        registry.finished(
            pausedItem,
            result: .paused(
                metrics: nil, message: "paused", replacementGeneration: .notOpened
            ),
            isShutdownCancellation: false
        )
        if case .paused = try await paused.value {} else {
            Issue.record("a user-paused request must resolve its RPC waiter immediately")
        }

        let second = Task { try await registry.wait(requestID: secondRequest.requestID) }
        await Task.yield()
        registry.finished(
            secondItem, result: .completed(metrics: nil, noSpeech: false, replacementGeneration: .notOpened),
            isShutdownCancellation: false
        )
        if case .completed = try await second.value {} else {
            Issue.record("completion of another request resolved with the wrong outcome")
        }
        #expect(!(await probe.hasReturned()))

        registry.finished(
            ProcessingQueueItemSummary(
                requestID: firstRequest.requestID, sessionID: sessionID, kind: .replacement, holdReason: nil
            ),
            result: .completed(metrics: nil, noSpeech: false, replacementGeneration: .notOpened),
            isShutdownCancellation: false
        )
        if case .completed = try await first.value {} else {
            Issue.record("held request did not complete after resuming")
        }
        #expect(await probe.hasReturned())
    }

    @Test func shutdownSweepsQueuedWaitersButPreservesActiveAndReportedOutcomes() async throws {
        let registry = EngineCompletionRegistry()
        let pending = PendingProcessing.finalize(sessionID: UUID(), metadataPolicy: .reject)
        let held = PendingProcessing.finalize(sessionID: UUID(), metadataPolicy: .reject)
        let modelHeld = PendingProcessing.finalize(sessionID: UUID(), metadataPolicy: .reject)
        let active = PendingProcessing.finalize(sessionID: UUID(), metadataPolicy: .reject)
        let reported = PendingProcessing.finalize(sessionID: UUID(), metadataPolicy: .reject)
        var queue = SessionProcessingQueue()
        try queue.enqueue(pending)
        queue.hold(held, reason: .inference(.thermal))
        queue.holdForModels(modelHeld)
        queue.begin(active)
        for request in [pending, held, modelHeld, active, reported] {
            registry.register(requestID: request.requestID, terminalReplyClaim: {})
        }
        let activeProbe = RPCCompletionProbe()
        let pendingWaiter = Task { try await registry.wait(requestID: pending.requestID) }
        let heldWaiter = Task { try await registry.wait(requestID: held.requestID) }
        let modelHeldWaiter = Task { try await registry.wait(requestID: modelHeld.requestID) }
        let activeWaiter = Task {
            let outcome = try await registry.wait(requestID: active.requestID)
            await activeProbe.markReturned()
            return outcome
        }
        await Task.yield()
        registry.finished(
            ProcessingQueueItemSummary(
                requestID: reported.requestID, sessionID: reported.sessionID, kind: .finalization, holdReason: nil
            ),
            result: .failed(
                message: "durable failure", metrics: nil, replacementGeneration: .notOpened
            ),
            isShutdownCancellation: false
        )

        registry.finishPendingAndHeldForShutdown(summaries: queue.summaries)
        registry.finishPendingAndHeldForShutdown(summaries: queue.summaries)
        if case .paused = try await pendingWaiter.value {} else { Issue.record("pending waiter not paused") }
        if case .paused = try await heldWaiter.value {} else { Issue.record("held waiter not paused") }
        if case .paused = try await modelHeldWaiter.value {} else { Issue.record("model-held waiter not paused") }
        for _ in 0..<20 { await Task.yield() }
        #expect(!(await activeProbe.hasReturned()))

        registry.finishRemainingForShutdown()
        registry.finishRemainingForShutdown()
        if case .paused = try await activeWaiter.value {} else {
            Issue.record("timed-out active waiter was not resolved as paused")
        }
        if case .failed(let message) = try await registry.wait(requestID: reported.requestID) {
            #expect(message == "durable failure")
        } else {
            Issue.record("shutdown replaced an already reported durable failure")
        }
    }

    @Test(.timeLimit(.minutes(10)))
    fileprivate func shutdownDeadlineResolvesActiveReprocessWhilePreparationWaits() async throws {
        let gate = UncancellableGate()
        let preparationGate = UncancellableGate()
        let provider = GatedInferenceProvider(gate: gate, holdCall: 3)
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let h = ApplicationHarness(
            root: root, provider: provider, shutdownPauseTimeout: .milliseconds(120)
        )
        h.start()
        try await h.hello()
        try await h.replaceSettings(engineTestSettings(), expectedRevision: nil)
        await h.awaitModels()
        let input = root.appending(path: "shutdown-held.wav")
        try Data("fake wav".utf8).write(to: input)
        guard case let .sessionImport(imported) = try await h.call(
            "session.import", payload: "{\"input_path\":\(String(decoding: try JSONEncoder().encode(input.path), as: UTF8.self))}"
        ) else {
            Issue.record("session.import did not return a session")
            return
        }
        _ = try await h.waitForSession(status: .finalized)
        await h.app.core.processingCoordinator.waitUntilIdle()

        let probe = RPCCompletionProbe()
        let reprocess = Task {
            let code: EngineErrorCode?
            do {
                _ = try await h.call("session.reprocess", payload: "{\"session_id\":\"\(imported.sessionID)\"}")
                code = nil
            } catch let error as CommandFailure {
                code = error.failure.code
            } catch {
                code = nil
            }
            await probe.markReturned()
            return code
        }
        try await gate.waitUntilEntered()
        h.app.core.preparationTask = Task { try? await preparationGate.suspend() }
        try await preparationGate.waitUntilEntered()
        let shutdown = Task { try await h.call("shutdown") }
        while !h.app.core.isShuttingDown { await Task.yield() }

        #expect(await reprocess.value == .cancelled)
        #expect(await probe.hasReturned())
        await gate.release()
        await h.app.core.processingCoordinator.waitUntilIdle()
        await preparationGate.release()
        _ = try await shutdown.value
        _ = await h.exit()
    }

}
