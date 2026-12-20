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
        hasTranscriptRows: true, processingStatus: status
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
        .exported(SessionExportResult(folder: root.appending(path: "export"), warning: nil)), sessionID: id
    )

    await state.reprocess(sessionID: id)

    #expect(state.processingQueue.summaries.contains { $0.sessionID == id })
    #expect(state.sessionExports[id] == nil)
}

@MainActor
@Test("reprocessing is refused during a manual export", .timeLimit(.minutes(10)))
func reprocessIsRefusedWhileManualExportIsInProgress() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, _) = try makeState(root: root)
    let session = exportableSession(status: .complete)
    state.savedSessionOperations.replaceSessions([.readable(session)])
    guard case .ready(let attempt) = state.savedSessionOperations.beginExport(session, isMaintainingStorage: false) else {
        Issue.record("Expected a tracked export attempt")
        return
    }
    state.savedSessionOperations.resetExportDestination()

    await state.reprocess(sessionID: session.sessionID)

    #expect(state.processingStatusText == "このセッションは書き出し中のため再処理できません")
    #expect(!state.processingQueue.sessionIDs.contains(session.sessionID))
    state.savedSessionOperations.cancelExport(attempt)
}

@MainActor
@Test func exportProbeFailureIsShownWithoutBeingCachedAsAnExportState() async throws {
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
    let exportDirectory = root.appending(path: "export-destination", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
    try state.exportDestination.save(directory: exportDirectory)
    state.exportDirectoryPath = state.exportDestination.path

    try FileManager.default.removeItem(at: exportDirectory)
    await state.probeExistingExport(sessionID: id)
    #expect(state.sessionExports[id] == nil)
    #expect(state.exportProbeFailures[id]?.hasPrefix("書き出し先を確認できません: ") == true)

    try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
    await state.probeExistingExport(sessionID: id)
    #expect(state.sessionExports[id] == nil)
    #expect(state.exportProbeFailures[id] == nil)
}

@MainActor
@Test func beginningAnExportClearsTheStaleProbeFailureEvenWhenTheWriteIsCancelled() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, _) = try makeState(root: root)
    let session = exportableSession(status: .complete)
    state.savedSessionOperations.replaceSessions([.readable(session)])
    state.exportProbeFailures[session.sessionID] = "書き出し先を確認できません: stale"

    let export = Task { await state.export(session) }
    export.cancel()
    await export.value

    #expect(state.exportProbeFailures[session.sessionID] == nil)
    #expect(state.sessionExports[session.sessionID] == nil)
}

@MainActor
@Test func beginningADecisionRetryForgetsTheSessionsExportState() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, _) = try makeState(root: root)
    let id = UUID()
    let export = SessionExportState.exported(SessionExportResult(folder: root.appending(path: "export"), warning: nil))
    state.savedSessionOperations.recordExistingExport(export, sessionID: id)

    state.processingDidChange(.began(ProcessingQueueItemSummary(
        requestID: UUID(), sessionID: id, kind: .decisionRetry, holdReason: nil
    )))

    #expect(state.sessionExports[id] == nil)
}

@MainActor
@Test(arguments: [ProcessingRequestKind.replacement, .decisionRetry])
func finishingATranscriptMutationForgetsTheSessionsExport(kind: ProcessingRequestKind) throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, _) = try makeState(root: root)
    let id = UUID()
    state.savedSessionOperations.recordExistingExport(
        .exported(SessionExportResult(folder: root.appending(path: "export"), warning: nil)), sessionID: id
    )
    state.exportProbeFailures[id] = "probe failure"
    let result = kind == .replacement
        ? SessionProcessingResult.completed(metrics: nil, noSpeech: false, replacementGeneration: .notOpened)
        : nil
    let item = ProcessingQueueItemSummary(requestID: UUID(), sessionID: id, kind: kind, holdReason: nil)

    state.processingDidChange(.finished(item, result))

    #expect(state.sessionExports[id] == nil)
    #expect(state.exportProbeFailures[id] == nil)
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
private func helpView(
    _ session: SavedSession,
    isMaintainingStorage: Bool,
    isModelHeld: Bool,
    modelPreparation: ModelPreparationStatus
) -> SavedSessionsView {
    let heldIDs: Set<UUID> = isModelHeld ? [session.sessionID] : []
    return SavedSessionsView(
        sessions: [.readable(session)], selectedSessionURL: session.sessionURL,
        isRecordingOrImporting: false, isMaintainingStorage: isMaintainingStorage,
        queuedSessionIDs: heldIDs, modelHeldSessionIDs: heldIDs,
        modelWaitingText: modelPreparation.waitingText, sessionExports: [:], exportProbeFailures: [:], hasExportDestination: true,
        onRefresh: {}, onSelect: { _ in }, onReprocess: { _ in }, onExport: { _ in },
        onRevealExport: { _ in }, onRevealSessionFolder: { _ in }
    )
}

@MainActor
@Test(arguments: [false, true])
func modelHeldSessionHelpExplainsModelPreparation(failed: Bool) {
    let session = exportableSession(status: .notProcessed)
    var modelPreparation = ModelPreparationStatus.initial
    if failed { modelPreparation.models[.asr] = .failed("テスト") }
    let view = helpView(session, isMaintainingStorage: false, isModelHeld: true, modelPreparation: modelPreparation)
    let expected = failed ? "モデルを準備できませんでした: テスト。設定の「モデルを取得」で再試行できます" : "モデルの取得後に文字起こしします"
    #expect(view.reprocessHelp(.readable(session)) == expected)
    #expect(view.exportHelp(session) == expected)
}

@MainActor
@Test func maintenanceReprocessHelpExplainsStorageCleanup() {
    let session = exportableSession(status: .complete)
    let view = helpView(session, isMaintainingStorage: true, isModelHeld: false, modelPreparation: .initial)
    #expect(view.reprocessHelp(.readable(session)) == "起動時の保存データの整理中は再処理できません")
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
