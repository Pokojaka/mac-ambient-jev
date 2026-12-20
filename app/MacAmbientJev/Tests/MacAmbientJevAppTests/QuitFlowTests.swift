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
        #expect(environment.events.last == "failure:\(QuitStopError.recordingNotSaved("disk full").localizedDescription)")
    }
}

@MainActor
private func makeQuitState(
    engine: FakeAppCaptureEngine, paths: AppPaths, defaults: UserDefaults
) -> AppState {
    AppState(
        paths: paths, captureEngine: engine, microphoneAccess: { true }, pausesProcessing: true,
        userDefaults: defaults, engines: productionEngines(paths: paths), modelProvisioning: ReadyModelProvisioning(),
        makeLiveVADSession: idleLiveVADFactory(), thermalMonitor: TestThermalMonitor(.nominal),
        liveTranscriptionSleep: { try await Task.sleep(for: $0) }
    )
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
    guard case .ready(let attempt) = state.savedSessionOperations.beginExport(session, isMaintainingStorage: false) else {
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
