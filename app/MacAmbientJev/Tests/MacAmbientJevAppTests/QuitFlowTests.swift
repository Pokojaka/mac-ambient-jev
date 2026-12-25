import Combine
import Foundation
import Testing
@testable import MacAmbientJev
import MacAmbientJevCapture
import MacAmbientJevCore
import MacAmbientJevPipeline

@MainActor
private final class FakeQuitEnvironment: QuitFlowEnvironment {
    var quitActivities: [QuitActivity]
    var confirmAnswer = true
    var failureAnswer = true
    var stopError: (any Error)?
    private(set) var events: [String] = []
    private(set) var beginQuitCount = 0

    init(activities: [QuitActivity]) { quitActivities = activities }

    func beginQuit() {
        beginQuitCount += 1
        events.append("begin")
    }

    func confirmQuit(_ activities: [QuitActivity]) -> Bool {
        events.append("confirm:\(activities)")
        return confirmAnswer
    }

    func stopForQuit() async throws {
        events.append("stop")
        if let stopError { throw stopError }
    }

    func confirmQuitAfterFailure(_ message: String) -> Bool {
        events.append("failure:\(message)")
        return failureAnswer
    }

    func resumeAfterCancelledQuit() async {
        events.append("resume")
    }
}

@Test(arguments: [
    (RecordingPhase.idle, false, [QuitActivity]()),
    (.requestingPermission, false, []),
    (.starting, false, [.recording]),
    (.recording, false, [.recording]),
    (.stopping, false, [.recording]),
    (.importing, false, [.importing]),
    (.idle, true, [.processing]),
    (.recording, true, [.recording, .processing]),
])
func quitPolicyListsTheInterruptedWork(phase: RecordingPhase, hasProcessing: Bool, expected: [QuitActivity]) {
    #expect(QuitPolicy.activities(recordingPhase: phase, hasProcessing: hasProcessing) == expected)
}

@MainActor
@Test("nothing busy quits at once without asking", .timeLimit(.minutes(10)))
func idleAppQuitsWithoutConfirmation() async {
    let environment = FakeQuitEnvironment(activities: [])
    let flow = QuitFlow(environment: environment)
    #expect(!flow.needsConfirmation)
    #expect(await flow.shouldTerminate())
    #expect(environment.events.isEmpty)
}

@MainActor
@Test("cancel keeps the app running and changes nothing", .timeLimit(.minutes(10)))
func cancelDoesNotQuitOrStop() async {
    let environment = FakeQuitEnvironment(activities: [.recording])
    environment.confirmAnswer = false
    #expect(await QuitFlow(environment: environment).shouldTerminate() == false)
    #expect(environment.events == ["begin", "confirm:[MacAmbientJev.QuitActivity.recording]"])
}

@MainActor
@Test("quit stops the work first and terminates only afterwards", .timeLimit(.minutes(10)))
func confirmedQuitStopsThenTerminates() async {
    let environment = FakeQuitEnvironment(activities: [.recording, .processing])
    #expect(await QuitFlow(environment: environment).shouldTerminate())
    #expect(environment.events.count == 3)
    #expect(environment.events.first == "begin")
    #expect(environment.events.last == "stop")
}

@MainActor
@Test("a failed stop is shown and the app quits only when confirmed again", .timeLimit(.minutes(10)))
func failedStopNeedsASecondConfirmation() async {
    for answer in [true, false] {
        let environment = FakeQuitEnvironment(activities: [.recording])
        environment.stopError = QuitStopError.recordingNotSaved("disk full")
        environment.failureAnswer = answer
        #expect(await QuitFlow(environment: environment).shouldTerminate() == answer)
        let failure = "failure:\(QuitStopError.recordingNotSaved("disk full").localizedDescription)"
        #expect(environment.events.last == (answer ? failure : "resume"))
        #expect(environment.events.contains(failure))
    }
}

@MainActor
private func startQuitStopping(_ state: AppState) async -> Task<Void, any Error> {
    let (stopping, didStop) = AsyncStream<Void>.makeStream()
    let observation = state.$isStoppingForQuit.sink { if $0 { didStop.yield() } }
    defer { observation.cancel() }
    let quit = Task { @MainActor in try await state.stopForQuit() }
    var signals = stopping.makeAsyncIterator()
    _ = await signals.next()
    return quit
}

@MainActor
private func makeQuitState(
    engine: FakeAppCaptureEngine, paths: AppPaths, defaults: UserDefaults,
    microphoneAccess: @escaping @MainActor () async -> Bool = { true }
) -> AppState {
    AppState(
        paths: paths, captureEngine: engine, microphoneAccess: microphoneAccess, pausesProcessing: true,
        userDefaults: defaults, engines: productionEngines(paths: paths), modelProvisioning: ReadyModelProvisioning(),
        makeLiveVADSession: idleLiveVADFactory(), thermalMonitor: TestThermalMonitor(.nominal),
        liveTranscriptionSleep: { try await Task.sleep(for: $0) }
    )
}

@MainActor
@Test(.timeLimit(.minutes(10)), arguments: [true, false])
func quitWhileWaitingForMicrophonePermissionRefusesRecording(authorized: Bool) async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let gate = QuitGate()
    await gate.arm()
    let engine = FakeAppCaptureEngine()
    engine.stopResult = cleanStopResult(testCheckpoint())
    let state = makeQuitState(engine: engine, paths: paths, defaults: defaults, microphoneAccess: {
        await gate.waitIfArmed()
        return authorized
    })
    let start = Task { @MainActor in await state.startRecording() }
    await gate.waitUntilSuspended()
    #expect(state.recordingPhase == .requestingPermission)
    let quit = await startQuitStopping(state)
    await gate.release()
    await start.value
    #expect(engine.starts == 0)
    #expect(state.recordingPhase == .idle)
    #expect(state.statusText == "終了処理中のため録音を開始できません")
    #expect(state.statusTone == .error)
    if state.recordingPhase == .recording { await state.stopRecording() }
    try await quit.value
}

@MainActor
@Test("an export in progress requires quit confirmation after destination changes")
func exportInProgressRequiresQuitConfirmationAfterDestinationChange() throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let state = makeQuitState(engine: FakeAppCaptureEngine(), paths: paths, defaults: defaults)
    let session = SavedSession(
        sessionID: UUID(), sessionURL: URL(fileURLWithPath: "/sessions/s"), createdAt: .distantPast,
        source: .imported(originalFilename: "s.wav"), duration: .seconds(1),
        audio: .available(.importedOriginal(URL(fileURLWithPath: "/sessions/s/a.wav"), timeline: nil)),
        hasTranscriptRows: true, processingStatus: .complete
    )
    guard case .ready(let attempt) = state.savedSessionOperations.beginExport(session, isMaintainingStorage: false, cacheable: true) else {
        Issue.record("Expected a tracked export attempt")
        return
    }
    state.savedSessionOperations.resetExportDestination()
    let flow = QuitFlow(environment: AppQuitEnvironment(appState: state))

    #expect(flow.needsConfirmation)
    #expect(state.quitActivities.map(\.inProgressText) == ["書き出し中です。書き出しを中断してから終了します。"])
    state.savedSessionOperations.cancelExport(attempt)
    #expect(!flow.needsConfirmation)
}

@MainActor
@Test("stopping for quit saves the recording through the Stop path", .timeLimit(.minutes(10)))
func stopForQuitSavesTheRecording() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    var startedSessionID: UUID?
    let engine = FakeAppCaptureEngine()
    engine.onStart = { startedSessionID = $0 }
    engine.stopResult = cleanStopResult(testCheckpoint())
    let state = makeQuitState(engine: engine, paths: paths, defaults: defaults)

    #expect(state.quitActivities.isEmpty)
    await state.startRecording()
    let sessionID = try #require(startedSessionID)
    #expect(state.quitActivities == [.recording])

    try await state.stopForQuit()

    #expect(engine.events == ["start", "stop"])
    #expect(state.recordingPhase == .idle)
    #expect(state.processingQueue.summaries.contains { $0.sessionID == sessionID })
}

@MainActor
@Test("quit pauses admission before the recording stops and hands the recording off without running it", .timeLimit(.minutes(10)))
func stopForQuitPausesBeforeStoppingTheRecording() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    var startedSessionID: UUID?
    let engine = FakeAppCaptureEngine()
    engine.onStart = { startedSessionID = $0 }
    engine.stopResult = cleanStopResult(testCheckpoint())
    let state = AppState(
        paths: paths, captureEngine: engine, microphoneAccess: { true }, pausesProcessing: false,
        userDefaults: defaults, engines: productionEngines(paths: paths), modelProvisioning: ReadyModelProvisioning(),
        makeLiveVADSession: idleLiveVADFactory(), thermalMonitor: TestThermalMonitor(.nominal),
        liveTranscriptionSleep: { try await Task.sleep(for: $0) }
    )
    await state.startRecording()
    let sessionID = try #require(startedSessionID)
    var pausedWhenCaptureStopped = false
    engine.onStop = { pausedWhenCaptureStopped = state.isStoppingForQuit && state.pausesProcessing }

    try await state.stopForQuit()

    #expect(pausedWhenCaptureStopped)
    #expect(!state.processingCoordinator.isDraining)
    #expect(state.processingQueue.summaries.contains { $0.sessionID == sessionID })
}

@MainActor
@Test("no export starts once the quit is confirmed, even while an import is still ending", .timeLimit(.minutes(10)))
func stopForQuitRefusesNewExportsWhileWaitingForAnImport() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let state = makeQuitState(engine: FakeAppCaptureEngine(), paths: paths, defaults: defaults)
    let session = SavedSession(
        sessionID: UUID(), sessionURL: URL(fileURLWithPath: "/sessions/s"), createdAt: .distantPast,
        source: .imported(originalFilename: "s.wav"), duration: .seconds(1),
        audio: .available(.importedOriginal(URL(fileURLWithPath: "/sessions/s/a.wav"), timeline: nil)),
        hasTranscriptRows: true, processingStatus: .complete
    )
    state.savedSessionOperations.replaceSessions([.readable(session)])
    state.recording.beginImport()
    let quit = await startQuitStopping(state)
    #expect(state.isStoppingForQuit)

    await state.export(session)

    #expect(state.savedSessionOperations.exportState(sessionID: session.sessionID) == nil)
    state.recording.finish()
    try await quit.value
}

@MainActor
@Test("cancelling the quit after a failed stop resumes admission and processing", .timeLimit(.minutes(10)))
func resumeAfterCancelledQuitRestoresNormalOperation() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let engine = FakeAppCaptureEngine()
    engine.stopError = AudioCaptureStopFailure()
    let state = AppState(
        paths: paths, captureEngine: engine, microphoneAccess: { true }, pausesProcessing: false,
        userDefaults: defaults, engines: productionEngines(paths: paths), modelProvisioning: ReadyModelProvisioning(),
        makeLiveVADSession: idleLiveVADFactory(), thermalMonitor: TestThermalMonitor(.nominal),
        liveTranscriptionSleep: { try await Task.sleep(for: $0) }
    )
    await state.startRecording()
    await #expect(throws: QuitStopError.self) { try await state.stopForQuit() }
    #expect(state.isStoppingForQuit)
    #expect(state.pausesProcessing)

    await state.resumeAfterCancelledQuit()

    #expect(!state.isStoppingForQuit)
    #expect(!state.pausesProcessing)
}

@MainActor
@Test("a recording that cannot be saved fails the stop for quit", .timeLimit(.minutes(10)))
func stopForQuitReportsAnUnsavedRecording() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let engine = FakeAppCaptureEngine()
    engine.stopError = AudioCaptureStopFailure()
    let state = makeQuitState(engine: engine, paths: paths, defaults: defaults)
    await state.startRecording()

    await #expect(throws: QuitStopError.self) { try await state.stopForQuit() }
    #expect(state.recordingPhase == .idle)
}

@MainActor
@Test("a recording failure that happens while the quit confirmation is open fails the stop for quit", .timeLimit(.minutes(10)))
func stopForQuitReportsAFailureFromDuringConfirmation() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let state = makeQuitState(engine: FakeAppCaptureEngine(), paths: paths, defaults: defaults)
    await state.startRecording()
    #expect(state.quitActivities == [.recording])

    AppQuitEnvironment(appState: state).beginQuit()
    state.recordingDidFinish(.failed("disk full while dialog open"))
    #expect(state.recordingPhase == .idle)

    await #expect(throws: QuitStopError.recordingNotSaved("disk full while dialog open")) {
        try await state.stopForQuit()
    }
}

@MainActor
@Test("a recording failure from before the quit confirmation does not fail the stop for quit", .timeLimit(.minutes(10)))
func stopForQuitIgnoresAFailureFromBeforeConfirmation() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let state = makeQuitState(engine: FakeAppCaptureEngine(), paths: paths, defaults: defaults)
    state.recordingDidFinish(.failed("old failure"))

    AppQuitEnvironment(appState: state).beginQuit()

    try await state.stopForQuit()
}

private struct AudioCaptureStopFailure: Error, LocalizedError {
    var errorDescription: String? { "stop failed" }
}

@MainActor
@Test("an import in progress counts as busy", .timeLimit(.minutes(10)))
func importingIsBusy() throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let state = makeQuitState(engine: FakeAppCaptureEngine(), paths: paths, defaults: defaults)
    state.recording.beginImport()
    #expect(state.quitActivities == [.importing])
}

private actor QuitGate {
    private var armed = false
    private var suspended = false
    private var entered: [CheckedContinuation<Void, Never>] = []
    private var released: [CheckedContinuation<Void, Never>] = []

    func arm() { armed = true; suspended = false }

    func waitIfArmed() async {
        guard armed else { return }
        suspended = true
        entered.forEach { $0.resume() }
        entered.removeAll()
        await withCheckedContinuation { released.append($0) }
    }

    func waitUntilSuspended() async {
        if suspended { return }
        await withCheckedContinuation { entered.append($0) }
    }

    func release() {
        armed = false
        suspended = false
        released.forEach { $0.resume() }
        released.removeAll()
    }
}

private actor GatedASR: ASREngine {
    nonisolated let provenance = RunProvenance(engine: "gated-asr", model: nil, version: "test", configuration: [:])
    private let gate: QuitGate
    init(gate: QuitGate) { self.gate = gate }
    func prepare() async throws {}
    func unload() async {}
    func transcribe(_ input: ASRAudioInput) async throws -> ASRResult {
        await gate.waitIfArmed()
        try Task.checkCancellation()
        return ASRResult(text: "テスト発話", detectedLanguage: "ja")
    }
}

private struct OneSegmentVAD: SessionVADSegmenter {
    let provenance = RunProvenance(engine: "one-segment-vad", model: nil, version: "test", configuration: [:])
    func segment(reader: any TimelineAudioReading, runID: String) async throws -> [SegmentReference] {
        [SegmentReference(segmentationRunID: runID, segmentID: "seg_0", speechRanges: [0..<8_000])]
    }
}

private struct TwoSegmentVAD: SessionVADSegmenter {
    let provenance = RunProvenance(engine: "two-segment-vad", model: nil, version: "test", configuration: [:])
    func segment(reader: any TimelineAudioReading, runID: String) async throws -> [SegmentReference] {
        [
            SegmentReference(segmentationRunID: runID, segmentID: "seg_0", speechRanges: [0..<8_000]),
            SegmentReference(segmentationRunID: runID, segmentID: "seg_1", speechRanges: [8_000..<16_000]),
        ]
    }
}

private struct GatedModelProvisioning: ModelProvisioning {
    let gate: QuitGate
    func byteCount(_ model: MacModel) -> Int64 { 1 }
    func isFetched(_ model: MacModel) -> Bool { true }
    func fetch(_ model: MacModel, progress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {}
    func verify(_ model: MacModel) async throws { await gate.waitIfArmed() }
}

private func pendingImportedSession(paths: AppPaths, root: URL) throws -> UUID {
    func le32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) } }
    func le16(_ value: Int) -> [UInt8] { (0..<2).map { UInt8((value >> (8 * $0)) & 0xFF) } }
    let dataSize = 32_000
    var bytes = Array("RIFF".utf8) + le32(36 + dataSize) + Array("WAVEfmt ".utf8) + le32(16)
    bytes += le16(1) + le16(1) + le32(16_000) + le32(32_000) + le16(2) + le16(16)
    bytes += Array("data".utf8) + le32(dataSize) + [UInt8](repeating: 0, count: dataSize)
    let id = UUID()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = root.appending(path: "\(id.uuidString).wav")
    try Data(bytes).write(to: source)
    let sessionURL = try SessionBootstrapper(fileManager: .default).createSession(
        paths: paths, sessionID: id, source: .imported(originalFilename: source.lastPathComponent),
        createdAt: Date(), timeZone: TimeZone(secondsFromGMT: 0)!
    )
    _ = try AudioImporter().importFile(source, into: sessionURL)
    return id
}

@MainActor
private func gatedState(
    engine: FakeAppCaptureEngine, paths: AppPaths, defaults: UserDefaults,
    asrGate: QuitGate, modelGate: QuitGate? = nil
) -> AppState {
    AppState(
        paths: paths, captureEngine: engine, microphoneAccess: { true }, pausesProcessing: false,
        userDefaults: defaults, engines: SessionProcessingEngines(asr: GatedASR(gate: asrGate), sessionVAD: OneSegmentVAD()),
        modelProvisioning: modelGate.map { GatedModelProvisioning(gate: $0) } ?? ReadyModelProvisioning(),
        makeLiveVADSession: idleLiveVADFactory(), thermalMonitor: TestThermalMonitor(.nominal),
        liveTranscriptionSleep: { try await Task.sleep(for: $0) }
    )
}

@MainActor
@Test("cancelling a quit whose paused drain is still ending resumes the parked work once the drain returns", .timeLimit(.minutes(10)))
func cancelledQuitResumesProcessingAfterTheCancelledDrainEnds() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let asrGate = QuitGate()
    await asrGate.arm()
    let engine = FakeAppCaptureEngine()
    engine.stopError = AudioCaptureStopFailure()
    let state = gatedState(engine: engine, paths: paths, defaults: defaults, asrGate: asrGate)
    await state.startupMaintenanceTask?.value
    state.prepareModels()
    await state.awaitModelPreparation()
    try #require(state.modelsReady)
    let sessionID = try pendingImportedSession(paths: paths, root: root)
    state.enqueueProcessing(.process(sessionID: sessionID, metadataPolicy: .reject))
    await asrGate.waitUntilSuspended()
    await state.startRecording()
    try #require(state.recordingPhase == .recording)
    await #expect(throws: QuitStopError.self) { try await state.stopForQuit() }
    try #require(state.processingCoordinator.isDraining)

    let (resumeStarting, didStartResume) = AsyncStream<Void>.makeStream()
    let resume = Task { @MainActor in
        didStartResume.yield()
        await state.resumeAfterCancelledQuit()
    }
    var signals = resumeStarting.makeAsyncIterator()
    _ = await signals.next()
    #expect(state.isStoppingForQuit)
    await asrGate.release()
    await resume.value
    await state.processingCoordinator.waitUntilIdle()

    #expect(!state.isStoppingForQuit)
    #expect(state.processingQueue.held.isEmpty)
    #expect(state.processingQueue.pending.isEmpty)
    #expect(state.processingQueue.summaries.isEmpty)
}

@MainActor
@Test("cancelling a quit releases the work that waited for models which became ready during the quit", .timeLimit(.minutes(10)))
func cancelledQuitReleasesModelHeldWork() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let modelGate = QuitGate()
    await modelGate.arm()
    let engine = FakeAppCaptureEngine()
    engine.stopError = AudioCaptureStopFailure()
    let state = gatedState(engine: engine, paths: paths, defaults: defaults, asrGate: QuitGate(), modelGate: modelGate)
    await state.startupMaintenanceTask?.value
    state.prepareModels()
    let sessionID = try pendingImportedSession(paths: paths, root: root)
    state.enqueueProcessing(.process(sessionID: sessionID, metadataPolicy: .reject))
    await state.processingCoordinator.waitUntilIdle()
    try #require(state.processingQueue.modelHeld.count == 1)
    await state.startRecording()
    try #require(state.recordingPhase == .recording)
    await #expect(throws: QuitStopError.self) { try await state.stopForQuit() }

    await modelGate.release()
    await state.awaitModelPreparation()
    try #require(state.modelsReady)
    await state.resumeAfterCancelledQuit()
    await state.processingCoordinator.waitUntilIdle()

    #expect(state.processingQueue.modelHeld.isEmpty)
    #expect(state.processingQueue.summaries.isEmpty)
}

@MainActor
@Test("no recording, import, reprocess or decision retry starts while the quit is stopping", .timeLimit(.minutes(10)))
func quitStoppingRefusesNewWork() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let engine = FakeAppCaptureEngine()
    let state = gatedState(engine: engine, paths: paths, defaults: defaults, asrGate: QuitGate())
    await state.startupMaintenanceTask?.value
    let sessionID = try pendingImportedSession(paths: paths, root: root)
    state.refreshSavedSessions()
    state.isStoppingForQuit = true

    await state.startRecording()
    #expect(state.recordingPhase == .idle)
    #expect(engine.starts == 0)

    await state.importAudio(from: root.appending(path: "missing.wav"))
    #expect(state.recordingPhase == .idle)

    await state.reprocess(sessionID: sessionID)
    #expect(state.processingQueue.summaries.isEmpty)
    #expect(state.processingStatusText == "終了処理中のため再処理を開始できません")

    await state.retryDeferredDecisions()
    #expect(state.processingQueue.summaries.isEmpty)
    #expect(state.processingStatusText == "終了処理中のため判定の再試行を開始できません")
}

@MainActor
@Test("quit stopping refuses model preparation retry", .timeLimit(.minutes(10)))
func quitStoppingRefusesModelPreparationRetry() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let state = gatedState(engine: FakeAppCaptureEngine(), paths: paths, defaults: defaults, asrGate: QuitGate())
    await state.startupMaintenanceTask?.value
    try await state.stopForQuit()
    try #require(state.modelPhase == .idle)
    state.retryModelPreparation()
    #expect(state.modelPhase == .idle)
    #expect(state.processingStatusText == "終了処理中のためモデルの取得を開始できません")
    await state.awaitModelPreparation()
}

@MainActor
private func listedStatus(_ sessionID: UUID, in state: AppState) throws -> String {
    let session = try #require(state.readableSavedSession(sessionID))
    return SavedSessionsView(
        sessions: state.savedSessions, selectedSessionURL: nil,
        isRecordingOrImporting: false, isStoppingForQuit: state.isStoppingForQuit, isMaintainingStorage: false,
        queuedSessionIDs: state.queuedProcessingSessionIDs, modelHeldSessionIDs: [],
        thermalHeldSessionIDs: state.thermalHeldSessionIDs, processingSessionID: state.processingQueue.currentSessionID,
        modelWaitingText: "", sessionExports: [:], exportProbeFailures: [:], hasExportDestination: false,
        onRefresh: {}, onSelect: { _ in }, onReprocess: { _ in }, onExport: { _ in },
        onRevealExport: { _ in }, onRevealSessionFolder: { _ in }
    ).statusText(session)
}

@MainActor
@Test("processing interrupted by a quit is not reported as heat, and reads as running once the next launch resumes it", .timeLimit(.minutes(10)))
func quitInterruptionIsNotReportedAsHeat() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let firstGate = QuitGate()
    await firstGate.arm()
    let first = gatedState(engine: FakeAppCaptureEngine(), paths: paths, defaults: defaults, asrGate: firstGate)
    await first.startupMaintenanceTask?.value
    first.prepareModels()
    await first.awaitModelPreparation()
    let sessionID = try pendingImportedSession(paths: paths, root: root)
    first.enqueueProcessing(.process(sessionID: sessionID, metadataPolicy: .reject))
    await firstGate.waitUntilSuspended()
    let quit = await startQuitStopping(first)
    await firstGate.release()
    try await quit.value

    #expect(first.processingStatusText == "文字起こし処理を一時停止しています")
    #expect(first.readableSavedSession(sessionID)?.processingStatus == .paused)
    #expect(try listedStatus(sessionID, in: first) == "一時停止中")

    // The list is read while the recovered session waits for the models, and not again when processing resumes.
    let secondGate = QuitGate(), modelGate = QuitGate()
    await secondGate.arm()
    await modelGate.arm()
    let second = gatedState(
        engine: FakeAppCaptureEngine(), paths: paths, defaults: defaults, asrGate: secondGate, modelGate: modelGate
    )
    await second.startupMaintenanceTask?.value
    await second.processingCoordinator.waitUntilIdle()
    second.refreshSavedSessions()
    await modelGate.release()
    await secondGate.waitUntilSuspended()
    #expect(second.readableSavedSession(sessionID)?.processingStatus == .paused)
    #expect(try listedStatus(sessionID, in: second) == "処理中")

    await secondGate.release()
    await second.processingCoordinator.waitUntilIdle()
    #expect(second.processingQueue.summaries.isEmpty)
}

@MainActor
@Test("processing held for heat is reported as heat", .timeLimit(.minutes(10)))
func heatHoldIsReportedAsHeat() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let asrGate = QuitGate()
    await asrGate.arm()
    let thermalMonitor = TestThermalMonitor(.nominal)
    let state = AppState(
        paths: paths, captureEngine: FakeAppCaptureEngine(), microphoneAccess: { true }, pausesProcessing: false,
        userDefaults: defaults, engines: SessionProcessingEngines(asr: GatedASR(gate: asrGate), sessionVAD: TwoSegmentVAD()),
        modelProvisioning: ReadyModelProvisioning(), makeLiveVADSession: idleLiveVADFactory(),
        thermalMonitor: thermalMonitor, liveTranscriptionSleep: { try await Task.sleep(for: $0) }
    )
    await state.startupMaintenanceTask?.value
    state.prepareModels()
    await state.awaitModelPreparation()
    let sessionID = try pendingImportedSession(paths: paths, root: root)
    state.enqueueProcessing(.process(sessionID: sessionID, metadataPolicy: .reject))
    await asrGate.waitUntilSuspended()
    thermalMonitor.pressure = .critical
    await asrGate.release()
    await state.processingCoordinator.waitUntilIdle()

    #expect(state.readableSavedSession(sessionID)?.processingStatus == .paused)
    #expect(state.processingStatusText == UserFacingStatus.processingPausedForHeat.text)
    #expect(try listedStatus(sessionID, in: state) == "一時停止中（発熱）")
}
