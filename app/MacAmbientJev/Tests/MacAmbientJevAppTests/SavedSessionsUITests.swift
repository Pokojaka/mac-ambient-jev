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

private func exportableSession(status: SavedSessionProcessingStatus) -> SavedSession {
    SavedSession(
        sessionID: UUID(), sessionURL: URL(fileURLWithPath: "/sessions/s"),
        createdAt: Date(timeIntervalSince1970: 0), source: .imported(originalFilename: "a.wav"),
        duration: .seconds(1),
        audio: .available(.importedOriginal(URL(fileURLWithPath: "/sessions/s/a.wav"), timeline: nil)),
        hasActiveTranscript: true, processingStatus: status
    )
}

@MainActor
@Test func reprocessForgetsTheSessionsExportState() async throws {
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
    state.savedSessionOperations.recordExistingExport(
        .exported(root.appending(path: "export")), sessionID: id
    )

    await state.reprocess(sessionID: id)

    #expect(state.processingQueue.summaries.contains { $0.sessionID == id })
    #expect(state.sessionExports[id] == nil)
}

@Test(arguments: [
    SavedSessionProcessingStatus.notProcessed, .running, .paused, .failed("x"), .failed(nil),
])
func exportIsUnavailableUntilProcessingCompletes(status: SavedSessionProcessingStatus) {
    #expect(exportableSession(status: status).exportUnavailableReason == "処理が完了していないため書き出せません")
}

@Test(arguments: [SavedSessionProcessingStatus.complete, .classificationPending])
func exportIsAvailableForCompleteSessions(status: SavedSessionProcessingStatus) {
    #expect(exportableSession(status: status).exportUnavailableReason == nil)
}

@MainActor
@Test func retryEventsLeaveTheDisplayedTranscriptHeaderAlone() throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, _) = try makeState(root: root)
    state.transcriptViewModel.setStatus("保存済み文字起こしを表示中")

    state.recoveryDidChange(.retryEmpty)
    #expect(state.transcriptViewModel.statusText == "保存済み文字起こしを表示中")
    #expect(state.processingStatusText == "再試行が必要な判定はありません")

    state.recoveryDidChange(.retryFailed("reason"))
    #expect(state.transcriptViewModel.statusText == "保存済み文字起こしを表示中")
    #expect(state.processingStatusText == "保留中の判定を確認できませんでした: reason")
}

@MainActor
@Test func queueWaitEventsLeaveAnUnqueuedDisplayedSessionHeaderAlone() throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, _) = try makeState(root: root)
    state.displayedSessionID = UUID()
    state.transcriptViewModel.setStatus("保存済み文字起こしを表示中")

    state.processingDidChange(.backlogged)
    #expect(state.transcriptViewModel.statusText == "保存済み文字起こしを表示中")
    state.processingDidChange(.next)
    #expect(state.transcriptViewModel.statusText == "保存済み文字起こしを表示中")
}
