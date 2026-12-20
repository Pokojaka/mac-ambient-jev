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

    init(activities: [QuitActivity]) { quitActivities = activities }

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
    #expect(environment.events == ["confirm:[MacAmbientJev.QuitActivity.recording]"])
}

@MainActor
@Test("quit stops the work first and terminates only afterwards", .timeLimit(.minutes(10)))
func confirmedQuitStopsThenTerminates() async {
    let environment = FakeQuitEnvironment(activities: [.recording, .processing])
    #expect(await QuitFlow(environment: environment).shouldTerminate())
    #expect(environment.events.count == 2)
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
