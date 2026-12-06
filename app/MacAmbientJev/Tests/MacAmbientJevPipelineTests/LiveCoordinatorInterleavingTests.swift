import Foundation
import Testing
@testable import MacAmbientJevCore
@testable import MacAmbientJevPipeline

enum InterleavingRole: Sendable {
    case primary, competitor
    @TaskLocal static var current: InterleavingRole = .primary
}

/// Every awaited call into an injected dependency is a scheduling point. A schedule `(k, j)` starts the
/// competing operation at the primary's k-th point, when the environment allows it there, runs it until
/// its j-th point (or to the end when `j` is nil), resumes the primary to the end, then resumes the competitor.
@MainActor
final class InterleavingScheduler {
    private let k: Int
    private let j: Int?
    private var competitor: (@MainActor () async -> Void)?
    var isEnabled: @MainActor () -> Bool = { true }
    private(set) var primaryPoints: [String] = []
    private(set) var competitorPoints: [String] = []
    private(set) var startedAt: String?
    private var competitorTask: Task<Void, Never>?
    private var primaryWaiting: CheckedContinuation<Void, Never>?
    private var competitorParked: CheckedContinuation<Void, Never>?

    init(k: Int, j: Int?, competitor: @escaping @MainActor () async -> Void) {
        self.k = k
        self.j = j
        self.competitor = competitor
    }

    func point(_ label: String) async {
        switch InterleavingRole.current {
        case .primary:
            primaryPoints.append(label)
            guard primaryPoints.count - 1 == k, isEnabled() else { return }
            await startCompetitor(at: label)
        case .competitor:
            competitorPoints.append(label)
            guard competitorPoints.count - 1 == j else { return }
            resumePrimary()
            await withCheckedContinuation { competitorParked = $0 }
        }
    }

    /// The primary operation returned: a competitor that has not started starts now (the sequential order).
    func primaryDidFinish() async {
        if competitor != nil, isEnabled() {
            primaryPoints.append("primary.returned")
            if primaryPoints.count - 1 == k { await startCompetitor(at: "primary.returned") }
        }
        competitorParked?.resume()
        competitorParked = nil
        await competitorTask?.value
    }

    private func startCompetitor(at label: String) async {
        guard let competitor else { return }
        self.competitor = nil
        startedAt = label
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            primaryWaiting = continuation
            competitorTask = Task { @MainActor in
                await InterleavingRole.$current.withValue(.competitor) { await competitor() }
                self.resumePrimary()
            }
        }
    }

    private func resumePrimary() {
        primaryWaiting?.resume()
        primaryWaiting = nil
    }
}

private struct InterleavingTestError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Live generations by session: whether each was sealed, completed or cancelled.
@MainActor
final class GenerationLedger {
    private(set) var started: [UUID] = []
    private(set) var completed: Set<UUID> = []
    private(set) var cancelled: Set<UUID> = []
    func start(_ id: UUID) { started.append(id) }
    func complete(_ id: UUID) { completed.insert(id) }
    func cancel(_ id: UUID) { cancelled.insert(id) }
    var open: [UUID] { started.filter { !completed.contains($0) && !cancelled.contains($0) } }
}

private actor ScheduledExecutor: LiveTranscriptionExecuting {
    private let scheduler: InterleavingScheduler
    private let ledger: GenerationLedger

    init(scheduler: InterleavingScheduler, ledger: GenerationLedger) {
        self.scheduler = scheduler
        self.ledger = ledger
    }

    func startLiveTranscription(
        sessionID: UUID, sampleRate: Double,
        onGenerationOpened: @escaping NativeSessionProcessor.GenerationOpenedHandler
    ) async throws -> String {
        await scheduler.point("executor.start")
        await ledger.start(sessionID)
        await onGenerationOpened(UUID())
        return "run-\(sessionID.uuidString.prefix(4))"
    }

    func registerLiveSegments(sessionID: UUID, segments: [SegmentReference]) async throws -> LiveASRProgress {
        await scheduler.point("executor.register")
        return LiveASRProgress(materializedSegments: [], completedCount: 0, failedCount: 0, pendingCount: 0)
    }

    func sealLiveSegmentation(sessionID: UUID, frameCount: Int64) async throws {
        await scheduler.point("executor.seal")
    }

    func completeLiveSegmentation(sessionID: UUID, frameCount: Int64, segmentCount: Int) async throws {
        await scheduler.point("executor.complete")
        await ledger.complete(sessionID)
    }

    func processLiveSegments(
        sessionID: UUID, segments: [SegmentReference], checkpoint: AudioCheckpoint,
        shouldPause: @escaping NativeSessionProcessor.PauseCheck,
        onStatus: NativeSessionProcessor.StatusHandler?, onUpdate: NativeSessionProcessor.UpdateHandler?
    ) async throws -> LiveASRProgress {
        await scheduler.point("executor.process")
        return LiveASRProgress(materializedSegments: [], completedCount: 0, failedCount: 0, pendingCount: 0)
    }

    func cancelLiveTranscription(sessionID: UUID) async {
        await scheduler.point("executor.cancel")
        await ledger.cancel(sessionID)
    }
}

private actor ScheduledVAD: LiveVADProcessing {
    nonisolated let segmentationRunID: String
    private let scheduler: InterleavingScheduler
    private let finishFails: Bool

    init(segmentationRunID: String, scheduler: InterleavingScheduler, finishFails: Bool) {
        self.segmentationRunID = segmentationRunID
        self.scheduler = scheduler
        self.finishFails = finishFails
    }

    func processAvailable(checkpoint: AudioCheckpoint) async throws -> LiveVADProgress {
        await scheduler.point("vad.process")
        return LiveVADProgress(emittedSegments: [], totalSegmentCount: 0, committedFrames: 0, micSpeechLevels: [])
    }

    func finish(checkpoint: AudioCheckpoint) async throws -> LiveVADProgress {
        await scheduler.point("vad.finish")
        if finishFails { throw InterleavingTestError(message: "VAD finish failed") }
        return LiveVADProgress(emittedSegments: [], totalSegmentCount: 1, committedFrames: 0, micSpeechLevels: [])
    }
}

@MainActor
private final class ScheduledLiveEffects: LiveTranscriptionEffects {
    var recordingSessionID: UUID?
    private let checkpoint: AudioCheckpoint
    private let scheduler: InterleavingScheduler

    init(recordingSessionID: UUID, checkpoint: AudioCheckpoint, scheduler: InterleavingScheduler) {
        self.recordingSessionID = recordingSessionID
        self.checkpoint = checkpoint
        self.scheduler = scheduler
    }

    func isCurrentRecording(_ sessionID: UUID) -> Bool { recordingSessionID == sessionID }
    func committedLiveCheckpoint() async throws -> AudioCheckpoint {
        await scheduler.point("effects.checkpoint")
        return checkpoint
    }
    func awaitIdleRelease() async { await scheduler.point("effects.idleRelease") }
    var modelPhase: ModelPreparationStatus.Phase { .ready }
    func awaitModelPreparation() async { await scheduler.point("effects.modelPreparation") }
    func liveStatusHandler(sessionID: UUID) -> NativeSessionProcessor.StatusHandler { { _ in } }
    func liveUpdateHandler(sessionID: UUID) -> NativeSessionProcessor.UpdateHandler { { _, _ in } }
    func liveGenerationDidOpen(sessionID: UUID, generationID: UUID) {}
    func liveDidChange(_ event: LiveTranscriptionEvent) {}
}

enum CaptureStopScenario: CaseIterable, Sendable {
    case saved, writerFailure, thrown
}

enum InterleavingStory: CaseIterable, Sendable {
    /// Recording A stops while recording B starts. The app starts B only after A reported `recordingDidFinish`.
    case stopThenStart
    /// Recording A is stopped while its live VAD is starting. The app accepts a stop once A is recording,
    /// which is before `startLiveSession` returns.
    case stopDuringStart
}

struct InterleavingScenario: Sendable, CustomStringConvertible {
    let story: InterleavingStory
    let capture: CaptureStopScenario
    let vadFinishFails: Bool
    var description: String { "\(story) capture=\(capture) vadFinishFails=\(vadFinishFails)" }

    static let all: [InterleavingScenario] = InterleavingStory.allCases.flatMap { story in
        CaptureStopScenario.allCases.flatMap { capture in
            [false, true].map { InterleavingScenario(story: story, capture: capture, vadFinishFails: $0) }
        }
    }
}

struct InterleavingRun: CustomStringConvertible {
    let scenario: InterleavingScenario
    let k: Int
    let j: Int?
    let startedAt: String?
    let primaryPoints: [String]
    let competitorPoints: [String]
    let violations: [String]
    var description: String {
        "\(scenario) k=\(k) j=\(j.map(String.init) ?? "end") competitor at \(startedAt ?? "-") | primary "
            + "\(primaryPoints.joined(separator: ">")) | competitor \(competitorPoints.joined(separator: ">")) | "
            + violations.joined(separator: "; ")
    }
}

@MainActor
private final class RunState {
    var finishReported = false
    var startedB = false
    var coordinator: LiveTranscriptionCoordinator!
    var liveEffects: ScheduledLiveEffects!
    var scheduler: InterleavingScheduler!
    var finish: (@MainActor () async -> Void)!
}

@MainActor
func runInterleaving(scenario: InterleavingScenario, k: Int, j: Int?) async throws -> InterleavingRun {
    let a = UUID(), b = UUID()
    let checkpoint = AudioCheckpoint(committedFrames: 700, sampleRate: 16_000, channelCount: 1,
                                     sampleFormat: .float32LE, chunkFiles: [], chunkFrameCounts: [], gapEvents: [])
    let state = LiveTranscriptionState()
    let run = RunState()
    let ledger = GenerationLedger()
    let scheduler = InterleavingScheduler(k: k, j: j) {
        switch scenario.story {
        case .stopThenStart:
            run.liveEffects.recordingSessionID = b
            try? await run.coordinator.startVAD(sessionID: b, checkpoint: checkpoint) { runID in
                ScheduledVAD(segmentationRunID: runID, scheduler: run.scheduler, finishFails: false)
            }
            run.startedB = true
        case .stopDuringStart:
            await run.finish()
        }
    }
    run.scheduler = scheduler
    if scenario.story == .stopThenStart { scheduler.isEnabled = { run.finishReported } }

    let liveEffects = ScheduledLiveEffects(recordingSessionID: a, checkpoint: checkpoint, scheduler: scheduler)
    run.liveEffects = liveEffects
    let coordinator = LiveTranscriptionCoordinator(
        state: state, effects: liveEffects, processor: ScheduledExecutor(scheduler: scheduler, ledger: ledger),
        thermalMonitor: InterleavingThermalMonitor()
    ) { _ in try await Task.sleep(for: .seconds(3_600)) }
    run.coordinator = coordinator

    let stop: CaptureStopPlan = switch scenario.capture {
    case .saved, .writerFailure:
        .succeed(AudioCaptureStopResult(
            checkpoint: checkpoint, didOverflow: false, dropoutCount: 0, gapCount: 0, totalGapFrames: 0,
            sleepAssertionHeld: false, writerFailure: scenario.capture == .writerFailure ? "disk full" : nil,
            systemAudioReleaseFailure: nil))
    case .thrown:
        .fail("capture stop failed")
    }
    let finishEffects = RecordingFinishEffectsFake(state: state, sessionID: a, stopPlan: stop, orderLog: FinishOrderLog())
    finishEffects.onCaptureStop = { await scheduler.point("effects.stopCapture") }
    finishEffects.onRecordingDidFinish = {
        run.finishReported = true
        liveEffects.recordingSessionID = nil
    }
    let processing = SessionProcessingCoordinator(
        effects: finishEffects,
        processor: FinishTestExecutor(state: state, sessionID: a, orderLog: FinishOrderLog()),
        thermalMonitor: InterleavingThermalMonitor()
    )
    run.finish = {
        await coordinator.finishRecording(sessionID: a, failureMessage: nil, processing: processing, effects: finishEffects)
    }
    let startA: @MainActor () async throws -> Void = {
        try await coordinator.startVAD(sessionID: a, checkpoint: checkpoint) { runID in
            ScheduledVAD(segmentationRunID: runID, scheduler: scheduler, finishFails: scenario.vadFinishFails)
        }
    }

    switch scenario.story {
    case .stopThenStart:
        try await startA()
        await run.finish()
    case .stopDuringStart:
        try? await startA()
    }
    await scheduler.primaryDidFinish()

    var violations: [String] = []
    if run.startedB, liveEffects.isCurrentRecording(b), !coordinator.processingWorkerSessionIDs.contains(b) {
        violations.append("current recording B lost its live VAD")
    }
    if run.startedB, liveEffects.isCurrentRecording(b), let text = state.vadFailureText {
        violations.append("current recording B shows VAD failure \"\(text)\"")
    }
    if run.finishReported, coordinator.processingWorkerSessionIDs.contains(a) {
        violations.append("stopped recording A still owns live work")
    }
    let finished = Set([a] + (run.startedB ? [] : [b]))
    for id in ledger.open where finished.contains(id) && run.finishReported {
        violations.append("live generation of stopped recording \(id == a ? "A" : "B") is neither completed nor cancelled")
    }
    await coordinator.stopVADPolling()
    return InterleavingRun(scenario: scenario, k: k, j: j, startedAt: scheduler.startedAt,
                           primaryPoints: scheduler.primaryPoints, competitorPoints: scheduler.competitorPoints,
                           violations: violations)
}

private struct InterleavingThermalMonitor: ThermalMonitoring {
    var isCritical: Bool { false }
    var liveASRDecision: LiveASRThermalDecision { .processNow }
    @MainActor
    func observeChanges(_ onChange: @escaping @MainActor @Sendable () -> Void) -> any ThermalStateObservation {
        InterleavingThermalObservation()
    }
}

private final class InterleavingThermalObservation: ThermalStateObservation {}

/// Enumerates every `(k, j)` until the primary has no k-th point and the competitor no j-th point.
@MainActor
func exploreInterleavings() async throws -> [InterleavingRun] {
    var runs: [InterleavingRun] = []
    for scenario in InterleavingScenario.all {
        var k = 0
        while true {
            let whole = try await runInterleaving(scenario: scenario, k: k, j: nil)
            runs.append(whole)
            if whole.startedAt != nil {
                for j in 0..<whole.competitorPoints.count {
                    runs.append(try await runInterleaving(scenario: scenario, k: k, j: j))
                }
            }
            if k >= whole.primaryPoints.count - 1 { break }
            k += 1
        }
    }
    return runs
}

@MainActor
@Test
func liveCoordinatorInterleavingsKeepOwnership() async throws {
    let runs = try await exploreInterleavings()
    #expect(runs.contains { $0.startedAt != nil })
    let failing = runs.filter { !$0.violations.isEmpty }
    #expect(failing.isEmpty, "\(failing.map(\.description).joined(separator: "\n"))")
}
