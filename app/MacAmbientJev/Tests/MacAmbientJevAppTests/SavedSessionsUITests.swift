import AppKit
import Foundation
import SwiftUI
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
    guard case .ready(let attempt) = state.savedSessionOperations.beginExport(session, isMaintainingStorage: false, cacheable: true) else {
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
@Test("a failed export probe is not cached as an export state", .timeLimit(.minutes(10)))
func exportProbeFailureIsShownWithoutBeingCachedAsAnExportState() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, paths) = try makeState(root: root)
    let (id, _) = try await completeImportedSession(paths: paths, root: root)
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

private func wavBytes(frames: Int) -> Data {
    func le32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) } }
    func le16(_ value: Int) -> [UInt8] { (0..<2).map { UInt8((value >> (8 * $0)) & 0xFF) } }
    let dataSize = frames * 2
    var bytes = Array("RIFF".utf8) + le32(36 + dataSize) + Array("WAVEfmt ".utf8) + le32(16)
    bytes += le16(1) + le16(1) + le32(16_000) + le32(32_000) + le16(2) + le16(16)
    bytes += Array("data".utf8) + le32(dataSize) + [UInt8](repeating: 0, count: dataSize)
    return Data(bytes)
}

/// An imported recording with one recognized segment, ready to export.
private func completeImportedSession(paths: AppPaths, root: URL) async throws -> (id: UUID, url: URL) {
    let id = UUID()
    let url = try SessionBootstrapper(fileManager: .default).createSession(
        paths: paths, sessionID: id, source: .imported(originalFilename: "a.wav"),
        createdAt: Date(), timeZone: TimeZone(secondsFromGMT: 0)!
    )
    let layout = SessionLayout(sessionURL: url)
    try FileManager.default.createDirectory(at: layout.audioDirectory, withIntermediateDirectories: true)
    try wavBytes(frames: 16_000).write(to: layout.audioDirectory.appending(path: "original.wav"))
    try SessionAudioStorageStore(layout: layout)
        .save(.importedOriginal(TimelineAudioInfo(committedFrames: 16_000, gapEvents: [])))
    let writer = try SessionWriter(sessionURL: url)
    let provenance = RunProvenance(engine: "export-test", model: nil, version: "1", configuration: [:])
    let generation = PipelineGeneration(
        id: UUID(), runs: ActiveRuns(segmentation: "seg", asr: "asr"), sampleRate: 16_000,
        segmentationProvenance: provenance, asrProvenance: provenance
    )
    _ = try await writer.append(generation.startEvent(sessionID: id))
    for (stage, runID) in [(ProcessingStage.segmentation, "seg"), (.asr, "asr")] {
        _ = try await writer.append(EventDraft(
            eventType: "processing.run.started", sessionID: id, processingRunID: runID,
            payload: ProcessingRunStartedPayload(stage: stage, provenance: provenance)
        ))
    }
    _ = try await writer.append(EventDraft.segmentCreated(
        sessionID: id, segment: SegmentReference(segmentationRunID: "seg", segmentID: "s01", speechRanges: [0..<16_000])
    ))
    _ = try await writer.append(EventDraft(
        eventType: "segmentation.input.sealed", sessionID: id, segmentationRunID: "seg",
        payload: SegmentationInputSealedPayload(frameCount: 16_000)
    ))
    _ = try await writer.append(EventDraft(
        eventType: "segmentation.completed", sessionID: id, segmentationRunID: "seg",
        payload: SegmentationCompletedPayload(consumedFrames: 16_000, segmentCount: 1)
    ))
    _ = try await writer.append(EventDraft(
        eventType: "processing.run.completed", sessionID: id, processingRunID: "seg",
        payload: ProcessingRunCompletedPayload(stage: .segmentation, succeeded: true, completedCount: 1, failedCount: 0)
    ))
    _ = try await writer.append(EventDraft(
        eventType: "asr.completed", sessionID: id, processingRunID: "asr", segmentationRunID: "seg",
        segmentID: "s01", sourceStartFrame: 0, sourceEndFrame: 16_000,
        payload: ASRCompletedEventPayload(text: "書き出しテスト", detectedLanguage: "ja", provenance: provenance)
    ))
    _ = try await writer.append(EventDraft(
        eventType: "processing.run.completed", sessionID: id, processingRunID: "asr",
        payload: ProcessingRunCompletedPayload(stage: .asr, succeeded: true, completedCount: 1, failedCount: 0)
    ))
    try ProcessingMetadataStore(sessionURL: url).save(
        ProcessingMetadata(generationID: generation.id, state: .complete, failureReason: nil)
    )
    return (id, url)
}

@MainActor
@Test("an export keeps writing to the destination it began with when the destination changes before the write starts", .timeLimit(.minutes(10)))
func exportWritesToTheDestinationCapturedWhenItBegan() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, paths) = try makeState(root: root)
    let (id, url) = try await completeImportedSession(paths: paths, root: root)
    state.refreshSavedSessions()
    let session = try #require(state.readableSavedSession(id))
    try #require(session.exportUnavailableReason == nil)
    let destinationA = root.appending(path: "destination-A", directoryHint: .isDirectory)
    let destinationB = root.appending(path: "destination-B", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: destinationA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: destinationB, withIntermediateDirectories: true)
    try state.exportDestination.save(directory: destinationA)
    state.exportDirectoryPath = state.exportDestination.path

    // `export` begins the write synchronously up to its first suspension, so once the task has
    // signalled its start and suspended, the write has begun with destination A captured.
    let (started, didStart) = AsyncStream<Void>.makeStream()
    let export = Task { @MainActor in
        didStart.yield()
        await state.export(session)
    }
    var startSignals = started.makeAsyncIterator()
    _ = await startSignals.next()
    try #require(state.exportTasks[id] != nil)
    try state.exportDestination.save(directory: destinationB)
    state.exportDirectoryPath = state.exportDestination.path
    state.savedSessionOperations.resetExportDestination()
    await export.value

    let bundleName = url.lastPathComponent
    #expect(FileManager.default.fileExists(atPath: destinationA.appending(path: bundleName).path))
    #expect(!FileManager.default.fileExists(atPath: destinationB.appending(path: bundleName).path))
    #expect(state.sessionExports[id] == nil)
}

@MainActor
@Test("a moved destination refreshes its displayed path", .timeLimit(.minutes(10)))
func exportRefreshPublishesTheMovedDestinationPath() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, paths) = try makeState(root: root)
    let (id, url) = try await completeImportedSession(paths: paths, root: root)
    state.refreshSavedSessions()
    let session = try #require(state.readableSavedSession(id))
    let oldDestination = root.appending(path: "destination-before-move", directoryHint: .isDirectory)
    let movedDestination = root.appending(path: "destination-after-move", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: oldDestination, withIntermediateDirectories: true)
    try state.exportDestination.save(directory: oldDestination)
    state.exportDirectoryPath = state.exportDestination.path
    try FileManager.default.moveItem(at: oldDestination, to: movedDestination)

    await state.export(session)

    try #require(FileManager.default.fileExists(atPath: movedDestination.appending(path: url.lastPathComponent).path))
    let storedPath = try #require(state.exportDestination.path)
    #expect(URL(fileURLWithPath: storedPath).resolvingSymlinksInPath().path == movedDestination.resolvingSymlinksInPath().path)
    #expect(state.exportDirectoryPath == storedPath)
}

@MainActor
@Test("probe failures clear when audio is lost", .timeLimit(.minutes(10)), arguments: [false, true])
func exportProbeFailureIsClearedWhenTheSessionLosesItsAudio(reselect: Bool) async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, paths) = try makeState(root: root)
    let (id, url) = try await completeImportedSession(paths: paths, root: root)
    state.refreshSavedSessions()
    let exportDirectory = root.appending(path: "export-destination", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
    try state.exportDestination.save(directory: exportDirectory)
    state.exportDirectoryPath = state.exportDestination.path
    try FileManager.default.removeItem(at: exportDirectory)
    await state.probeExistingExport(sessionID: id)
    try #require(state.exportProbeFailures[id] != nil)

    try FileManager.default.removeItem(at: url.appending(path: "audio", directoryHint: .isDirectory))
    if reselect {
        state.refreshSavedSessions()
        state.exportProbeFailures[id] = "書き出し先を確認できません: stale"
        state.selectSavedSession(sessionURL: url)
    } else {
        state.refreshSavedSessions()
    }

    #expect(try #require(state.readableSavedSession(id)).exportUnavailableReason != nil)
    #expect(state.exportProbeFailures[id] == nil)
}

@MainActor
@Test("probe failures clear when the transcript becomes unavailable", .timeLimit(.minutes(10)))
func exportProbeFailuresDoNotSurviveAnUnavailableTranscript() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, paths) = try makeState(root: root)
    let (id, url) = try await completeImportedSession(paths: paths, root: root)
    state.refreshSavedSessions()
    let exportDirectory = root.appending(path: "export-destination", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
    try state.exportDestination.save(directory: exportDirectory)
    state.exportDirectoryPath = state.exportDestination.path
    try FileManager.default.removeItem(at: exportDirectory)
    await state.probeExistingExport(sessionID: id)
    try #require(state.exportProbeFailures[id] != nil)

    try Data("{not-json}\n".utf8).write(to: SessionLayout(sessionURL: url).eventsURL)
    state.refreshSavedSessions()
    try #require(state.readableSavedSession(id)?.exportUnavailableReason != nil)
    #expect(state.exportProbeFailures[id] == nil)
    state.exportProbeFailures[id] = nil
    await state.probeExistingExport(sessionID: id)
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
    modelPreparation: ModelPreparationStatus,
    isStoppingForQuit: Bool
) -> SavedSessionsView {
    let heldIDs: Set<UUID> = isModelHeld ? [session.sessionID] : []
    return SavedSessionsView(
        sessions: [.readable(session)], selectedSessionURL: session.sessionURL,
        transcript: LiveTranscriptViewModel(),
        isRecordingOrImporting: false, isStoppingForQuit: isStoppingForQuit,
        isMaintainingStorage: isMaintainingStorage, queuedSessionIDs: heldIDs, modelHeldSessionIDs: heldIDs,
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
    let view = helpView(session, isMaintainingStorage: false, isModelHeld: true, modelPreparation: modelPreparation, isStoppingForQuit: false)
    let expected = failed ? "モデルを準備できませんでした: テスト。設定の「モデルを取得」で再試行できます" : "モデルの取得後に文字起こしします"
    #expect(view.reprocessHelp(.readable(session)) == expected)
    #expect(view.exportHelp(session) == expected)
}

@MainActor
@Test func maintenanceReprocessHelpExplainsStorageCleanup() {
    let session = exportableSession(status: .complete)
    let view = helpView(session, isMaintainingStorage: true, isModelHeld: false, modelPreparation: .initial, isStoppingForQuit: false)
    #expect(view.reprocessHelp(.readable(session)) == "起動時の保存データの整理中は再処理できません")
}

@MainActor
@Test func quitStoppingDisablesExportAndExplainsSavedSessionActions() {
    let session = exportableSession(status: .complete)
    let view = helpView(session, isMaintainingStorage: false, isModelHeld: false, modelPreparation: .initial, isStoppingForQuit: true)

    #expect(!view.canExport(session))
    #expect(view.exportHelp(session) == "終了処理中のため書き出しを開始できません")
    #expect(view.reprocessHelp(.readable(session)) == "終了処理中のため再処理を開始できません")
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

@MainActor
@Test("a stale bookmark refresh that moves the destination drops other sessions' cached export results", .timeLimit(.minutes(10)))
func staleBookmarkRefreshDropsCachedExportResultsForTheOldPath() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, paths) = try makeState(root: root)
    let (idA, urlA) = try await completeImportedSession(paths: paths, root: root)
    let (idB, urlB) = try await completeImportedSession(paths: paths, root: root)
    state.refreshSavedSessions()
    let sessionA = try #require(state.readableSavedSession(idA))
    let sessionB = try #require(state.readableSavedSession(idB))
    let oldDirectory = root.appending(path: "export-old", directoryHint: .isDirectory)
    let newDirectory = root.appending(path: "export-new", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: oldDirectory, withIntermediateDirectories: true)
    try state.exportDestination.save(directory: oldDirectory)
    state.exportDirectoryPath = state.exportDestination.path

    await state.export(sessionA)
    guard case .exported(let beforeMove)? = state.sessionExports[idA] else {
        Issue.record("expected session A exported")
        return
    }
    try #require(FileManager.default.fileExists(atPath: beforeMove.folder.path))

    try FileManager.default.moveItem(at: oldDirectory, to: newDirectory)
    await state.export(sessionB)
    try #require(state.exportDirectoryPath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        == newDirectory.resolvingSymlinksInPath().path)
    try #require(FileManager.default.fileExists(atPath: newDirectory.appending(path: urlA.lastPathComponent).path))
    try #require(FileManager.default.fileExists(atPath: newDirectory.appending(path: urlB.lastPathComponent).path))

    #expect(state.sessionExports[idA] == nil)
    await state.probeExistingExport(sessionID: idA)
    guard case .exported(let afterProbe)? = state.sessionExports[idA] else {
        Issue.record("expected session A re-probed against the new destination, got \(String(describing: state.sessionExports[idA]))")
        return
    }
    #expect(afterProbe.folder.resolvingSymlinksInPath().deletingLastPathComponent().path
        == newDirectory.resolvingSymlinksInPath().path)
    guard case .exported? = state.sessionExports[idB] else {
        Issue.record("expected the session that triggered the refresh to stay exported")
        return
    }
}

@MainActor
@Test("a probe that refreshes a stale bookmark keeps the export result it records", .timeLimit(.minutes(10)))
func staleBookmarkRefreshDuringProbeKeepsItsOwnExportResult() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, paths) = try makeState(root: root)
    let (id, url) = try await completeImportedSession(paths: paths, root: root)
    state.refreshSavedSessions()
    let session = try #require(state.readableSavedSession(id))
    let oldDirectory = root.appending(path: "export-old", directoryHint: .isDirectory)
    let newDirectory = root.appending(path: "export-new", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: oldDirectory, withIntermediateDirectories: true)
    try state.exportDestination.save(directory: oldDirectory)
    state.exportDirectoryPath = state.exportDestination.path

    await state.export(session)
    state.savedSessionOperations.clearExportResults()
    try #require(state.sessionExports[id] == nil)
    try FileManager.default.moveItem(at: oldDirectory, to: newDirectory)
    try #require(FileManager.default.fileExists(atPath: newDirectory.appending(path: url.lastPathComponent).path))

    await state.probeExistingExport(sessionID: id)

    #expect(state.exportDirectoryPath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        == newDirectory.resolvingSymlinksInPath().path)
    guard case .exported(let probed)? = state.sessionExports[id] else {
        Issue.record("expected the probe to keep the export it found, got \(String(describing: state.sessionExports[id]))")
        return
    }
    #expect(probed.folder.resolvingSymlinksInPath().deletingLastPathComponent().path
        == newDirectory.resolvingSymlinksInPath().path)
}

@MainActor
@Test("a stale bookmark refresh discards an in-flight write that targets the old path", .timeLimit(.minutes(10)))
func staleBookmarkRefreshDiscardsInFlightWritesToTheOldPath() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, paths) = try makeState(root: root)
    let (idA, _) = try await completeImportedSession(paths: paths, root: root)
    let (idB, _) = try await completeImportedSession(paths: paths, root: root)
    state.refreshSavedSessions()
    let sessionA = try #require(state.readableSavedSession(idA))
    let sessionB = try #require(state.readableSavedSession(idB))
    let oldDirectory = root.appending(path: "export-old", directoryHint: .isDirectory)
    let newDirectory = root.appending(path: "export-new", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: oldDirectory, withIntermediateDirectories: true)
    try state.exportDestination.save(directory: oldDirectory)
    state.exportDirectoryPath = state.exportDestination.path

    guard case .ready(let attemptA) = state.savedSessionOperations.beginExport(
        sessionA, isMaintainingStorage: false, cacheable: true
    ) else {
        Issue.record("expected session A export to begin")
        return
    }
    let resolvedOldDirectory = try ExportDestinationPath.resolve(oldDirectory.path)
    let resultA = try SessionExporter().export(session: sessionA, to: resolvedOldDirectory)
    try FileManager.default.moveItem(at: oldDirectory, to: newDirectory)

    await state.export(sessionB)
    try #require(state.exportDirectoryPath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        == newDirectory.resolvingSymlinksInPath().path)

    let cached = state.savedSessionOperations.completeExport(attemptA, result: resultA)
    #expect(!cached)
    #expect(state.sessionExports[idA] == nil)
    guard case .exported? = state.sessionExports[idB] else {
        Issue.record("expected the export that triggered the refresh to stay cached")
        return
    }
}

@MainActor
private func emptyTranscriptText(_ state: AppState, isQueued: Bool = false, modelHoldText: String? = nil) -> String {
    SavedTranscriptView(viewModel: state.transcriptViewModel, isQueued: isQueued, modelHoldText: modelHoldText).emptyText
}

@MainActor
@Test("selecting a recording shows its saved rows in the detail", .timeLimit(.minutes(10)))
func selectedRecordingShowsItsTranscriptRows() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, paths) = try makeState(root: root)
    let (_, url) = try await completeImportedSession(paths: paths, root: root)
    state.refreshSavedSessions()

    state.selectSavedSession(sessionURL: url)

    #expect(state.transcriptViewModel.rows.map(\.text) == ["書き出しテスト"])
    let withRows = NSHostingView(rootView: SavedTranscriptView(
        viewModel: state.transcriptViewModel, isQueued: false, modelHoldText: nil
    ))
    let headingOnly = NSHostingView(rootView: Text("文字起こし").font(.headline))
    #expect(withRows.fittingSize.height > headingOnly.fittingSize.height + 10)
}

@MainActor
@Test("a recording without rows explains why", .timeLimit(.minutes(10)))
func selectedRecordingWithoutRowsExplainsWhy() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (state, paths) = try makeState(root: root)
    let (_, unreadable) = try await completeImportedSession(paths: paths, root: root)
    try Data("broken\n".utf8).write(to: SessionLayout(sessionURL: unreadable).eventsURL)
    let source = root.appending(path: "b.wav")
    try wavBytes(frames: 16_000).write(to: source)
    let unprocessed = try SessionBootstrapper(fileManager: .default).createSession(
        paths: paths, sessionID: UUID(), source: .imported(originalFilename: "b.wav"),
        createdAt: Date(), timeZone: TimeZone(secondsFromGMT: 0)!
    )
    _ = try AudioImporter().importFile(source, into: unprocessed)
    let withoutAudio = try SessionBootstrapper(fileManager: .default).createSession(
        paths: paths, sessionID: UUID(), source: .recording(.microphone),
        createdAt: Date(), timeZone: TimeZone(secondsFromGMT: 0)!
    )
    state.refreshSavedSessions()

    state.selectSavedSession(sessionURL: unreadable)
    #expect(state.transcriptViewModel.rows.isEmpty)
    #expect(emptyTranscriptText(state).hasPrefix("保存済み文字起こしを読み込めませんでした: "))

    state.selectSavedSession(sessionURL: withoutAudio)
    #expect(emptyTranscriptText(state) == "保存済み音声を使えないため、文字起こしを表示できません")

    state.selectSavedSession(sessionURL: unprocessed)
    #expect(emptyTranscriptText(state) == "この録音には文字起こしがありません")
    #expect(emptyTranscriptText(state, isQueued: true) == "処理が進むと、できた行からここに表示します。")
    #expect(emptyTranscriptText(state, isQueued: true, modelHoldText: "モデルの取得後に文字起こしします")
        == "モデルの取得後に文字起こしします")
}
