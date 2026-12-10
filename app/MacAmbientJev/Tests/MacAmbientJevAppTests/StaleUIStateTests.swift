import Foundation
import Testing
@testable import MacAmbientJev
import MacAmbientJevCore
import MacAmbientJevPipeline
import MacAmbientJevRuntime

@MainActor
private func makeState(root: URL) throws -> (AppState, AppPaths) {
    let paths = AppPaths(applicationSupportURL: root, cacheURL: root, sessionsRootOverride: root)
    let (defaults, _) = try temporaryDefaults()
    let state = AppState(
        paths: paths, captureEngine: FakeAppCaptureEngine(), microphoneAccess: { false },
        pausesProcessing: true, userDefaults: defaults, engines: productionEngines(paths: paths),
        modelProvisioning: ReadyModelProvisioning(),
        makeLiveVADSession: idleLiveVADFactory(),
        thermalMonitor: TestThermalMonitor(.nominal),
        liveTranscriptionSleep: { try await Task.sleep(for: $0) }
    )
    return (state, paths)
}

private func tempRoot() -> URL {
    FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
}

private func createSession(_ paths: AppPaths, id: UUID = UUID()) throws -> UUID {
    _ = try SessionBootstrapper(fileManager: .default).createSession(
        paths: paths, sessionID: id, source: .recording(.microphone),
        createdAt: Date(), timeZone: TimeZone(secondsFromGMT: 0)!
    )
    return id
}

@MainActor
@Test func newSessionClearsPreviousSessionProcessingStatus() throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, _) = try makeState(root: root)
    state.processingState = .complete
    state.processingStatusText = "文字起こし完了"
    state.showNewSession(UUID())
    #expect(state.processingState == .idle)
    #expect(state.processingStatusText == nil)
}

@MainActor
@Test func newSessionResumesAutoFollow() throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, _) = try makeState(root: root)
    state.transcriptViewModel.pauseAutoFollow()
    state.showNewSession(UUID())
    #expect(state.transcriptViewModel.autoFollowEnabled)
}

@MainActor
@Test func selectingSavedSessionResumesAutoFollow() throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, paths) = try makeState(root: root)
    let id = try createSession(paths)
    state.refreshSavedSessions()
    state.transcriptViewModel.pauseAutoFollow()
    state.selectSavedSession(sessionID: id)
    #expect(state.transcriptViewModel.autoFollowEnabled)
}

@MainActor
@Test func recordingFinishRefreshesSavedSessions() throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, paths) = try makeState(root: root)
    state.refreshSavedSessions()
    let id = try createSession(paths)
    state.recordingDidFinish(.failed(nil))
    #expect(state.savedSessions.contains { $0.sessionID == id })
}

@MainActor
@Test func importRefreshesSavedSessionsAndYieldsTheMainActor() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, _) = try makeState(root: root)
    state.refreshSavedSessions()
    let source = root.appending(path: "in.wav")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data(count: 4_000_000).write(to: source)
    let importing = Task { await state.importAudio(from: source) }
    await Task.yield()
    #expect(state.statusText == UserFacingStatus.importingAudio.text)
    await importing.value
    let id = try #require(state.displayedSessionID)
    #expect(state.savedSessions.contains { $0.sessionID == id })
}

@MainActor
@Test func reprocessRefreshesSavedSessions() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, paths) = try makeState(root: root)
    let id = UUID()
    let source = root.appending(path: "a.wav")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data([0, 1, 2, 3]).write(to: source)
    let url = try SessionBootstrapper(fileManager: .default).createSession(
        paths: paths, sessionID: id, source: .imported(originalFilename: "a.wav"),
        createdAt: Date(), timeZone: TimeZone(secondsFromGMT: 0)!
    )
    _ = try AudioImporter().importFile(source, into: url)
    state.refreshSavedSessions()
    let later = try createSession(paths)
    await state.reprocess(sessionID: id)
    #expect(state.processingQueue.summaries.contains { $0.sessionID == id })
    #expect(state.savedSessions.contains { $0.sessionID == later })
}

@MainActor
@Test func completeIsNotShownWhileRecording() throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, _) = try makeState(root: root)
    let id = UUID()
    state.recording.start(sessionID: id)
    state.markRecordingStarted(sessionID: id)
    state.processingState = .running
    state.processingDidChange(.willFinishDrain)
    #expect(state.processingState != .complete)
}
