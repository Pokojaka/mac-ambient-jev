import Foundation
import Testing
import MacAmbientJevCore
@testable import MacAmbientJevPipeline

@Test
func savedSessionSelectionRejectsRecordingAndCanBeCleared() {
    var operations = SavedSessionOperations()
    let selectedURL = URL(fileURLWithPath: "/sessions/selected")
    let rejectedURL = URL(fileURLWithPath: "/sessions/rejected")

    let didSelectWhileIdle = operations.select(sessionURL: selectedURL, isRecording: false)
    #expect(didSelectWhileIdle)
    let didSelectWhileRecording = operations.select(sessionURL: rejectedURL, isRecording: true)
    #expect(!didSelectWhileRecording)
    #expect(operations.selectedSessionURL == selectedURL)

    operations.clearSelection()
    #expect(operations.selectedSessionURL == nil)
}

@Test
func readableSessionRequiresOneReadableSummary() {
    var operations = SavedSessionOperations()
    let session = makeSavedSession()

    operations.replaceSessions([.readable(session)])
    let uniqueMatch = operations.readableSession(session.sessionID)
    #expect(uniqueMatch == session)

    let unreadableSummary = SavedSessionSummary.unreadable(
        sessionURL: URL(fileURLWithPath: "/sessions/unreadable"),
        sessionID: session.sessionID,
        reason: "unreadable"
    )
    operations.replaceSessions([.readable(session), unreadableSummary])
    let duplicateMatch = operations.readableSession(session.sessionID)
    #expect(duplicateMatch == nil)

    operations.replaceSessions([unreadableSummary])
    let unreadableMatch = operations.readableSession(session.sessionID)
    #expect(unreadableMatch == nil)
}

@Test
func exportRejectsDuplicateStartAndRecordsCompletion() {
    var operations = SavedSessionOperations()
    let session = makeSavedSession()
    let folder = URL(fileURLWithPath: "/exports/session")
    let result = SessionExportResult(
        folder: folder,
        warning: .previousExportNotRemoved(path: "/exports/.previous", cleanupFailure: "cleanup refused")
    )

    guard case .ready(let attempt) = operations.beginExport(
        session, isMaintainingStorage: false, cacheable: true
    ) else {
        Issue.record("expected export to start")
        return
    }
    let duplicateStart = operations.beginExport(session, isMaintainingStorage: false, cacheable: true)
    #expect(duplicateStart == .alreadyExporting)

    operations.completeExport(attempt, result: result)
    #expect(operations.exports[session.sessionID] == .exported(result))
}

@Test
func failedExportCanBeRetried() {
    var operations = SavedSessionOperations()
    let session = makeSavedSession()

    guard case .ready(let attempt) = operations.beginExport(
        session, isMaintainingStorage: false, cacheable: true
    ) else {
        Issue.record("expected export to start")
        return
    }
    operations.failExport(attempt, message: "export failed")
    #expect(operations.exports[session.sessionID] == .failed("export failed"))

    guard case .ready = operations.beginExport(session, isMaintainingStorage: false, cacheable: true) else {
        Issue.record("expected export retry to start")
        return
    }
    #expect(operations.exports[session.sessionID] == .exporting)
}

@Test
func existingExportProbeDoesNotOverwriteCurrentState() {
    var operations = SavedSessionOperations()
    let session = makeSavedSession()
    let folder = URL(fileURLWithPath: "/exports/session")
    let result = SessionExportResult(folder: folder, warning: nil)

    guard case .ready = operations.beginExport(session, isMaintainingStorage: false, cacheable: true) else {
        Issue.record("expected export to start")
        return
    }
    operations.recordExistingExport(.exported(result), sessionID: session.sessionID)
    #expect(operations.exports[session.sessionID] == .exporting)
}

@Test
func resettingExportDestinationClearsExportStates() {
    var operations = SavedSessionOperations()
    let session = makeSavedSession()

    guard case .ready(let attempt) = operations.beginExport(
        session, isMaintainingStorage: false, cacheable: true
    ) else {
        Issue.record("expected export to start")
        return
    }
    operations.failExport(attempt, message: "export failed")
    operations.resetExportDestination()

    #expect(operations.exports.isEmpty)
}

@Test
func clearingExportResultsKeepsRunningWritesTracked() {
    var operations = SavedSessionOperations()
    let finished = makeSavedSession()
    let running = makeSavedSession()
    guard case .ready(let finishedAttempt) = operations.beginExport(
        finished, isMaintainingStorage: false, cacheable: true
    ), case .ready(let runningAttempt) = operations.beginExport(
        running, isMaintainingStorage: false, cacheable: true
    ) else { Issue.record("expected exports to start"); return }
    operations.completeExport(finishedAttempt, result: SessionExportResult(folder: URL(fileURLWithPath: "/exports/a"), warning: nil))

    operations.clearExportResults()

    #expect(operations.exports[finished.sessionID] == nil)
    #expect(operations.exports[running.sessionID] == .exporting)
    let didFinish = operations.completeExport(runningAttempt, result: SessionExportResult(folder: URL(fileURLWithPath: "/exports/b"), warning: nil))
    #expect(didFinish)
    #expect(operations.exports[running.sessionID] != nil)
}

@Test(arguments: [false, true])
func resettingExportDestinationKeepsTheWriteBusyAndDiscardsItsResult(failed: Bool) {
    var operations = SavedSessionOperations()
    let session = makeSavedSession()
    guard case .ready(let attempt) = operations.beginExport(
        session, isMaintainingStorage: false, cacheable: true
    ) else { Issue.record("expected export to start"); return }
    operations.resetExportDestination()
    #expect(operations.exports[session.sessionID] == .exporting)
    #expect(operations.beginExport(session, isMaintainingStorage: false, cacheable: true) == .alreadyExporting)
    let didFinish = failed
        ? operations.failExport(attempt, message: "export failed")
        : operations.completeExport(attempt, result: SessionExportResult(folder: URL(fileURLWithPath: "/exports/session"), warning: nil))
    #expect(!didFinish)
    #expect(operations.exports.isEmpty)
    guard case .ready = operations.beginExport(session, isMaintainingStorage: false, cacheable: true) else {
        Issue.record("expected export to start after the old write finished")
        return
    }
}

private func makeSavedSession(sessionID: UUID = UUID()) -> SavedSession {
    SavedSession(
        sessionID: sessionID,
        sessionURL: URL(fileURLWithPath: "/sessions/\(sessionID.uuidString)"),
        createdAt: Date(timeIntervalSince1970: 0),
        source: .recording(.microphone),
        duration: .unknown,
        audio: .missing,
        hasTranscriptRows: false,
        processingStatus: .notProcessed
    )
}
