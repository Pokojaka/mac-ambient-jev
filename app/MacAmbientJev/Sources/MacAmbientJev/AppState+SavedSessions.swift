import AppKit
import AVFoundation
import Combine
import Dispatch
import Foundation
import MacAmbientJevCore
import MacAmbientJevCapture
import MacAmbientJevPipeline
import MacAmbientJevRuntime
import UniformTypeIdentifiers

extension AppState {
    /// Lists folders only. Reading the catalog opens every session, which launch must not wait for.
    func findSavedRecordings() {
        do {
            hasSavedRecordings = try SavedSessionCatalog(fileManager: .default)
                .hasSessions(sessionsRoot: paths.sessionsRoot)
        } catch {
            processingStatusText = "保存済み録音を読み込めませんでした: \(error.localizedDescription)"
        }
    }

    func refreshSavedSessions() {
        do {
            try savedSessionOperations.refresh(sessionsRoot: paths.sessionsRoot)
            hasSavedRecordings = !savedSessions.isEmpty
            let probeable = Set(savedSessions.compactMap { summary -> UUID? in
                guard case .readable(let session) = summary, session.exportUnavailableReason == nil else { return nil }
                return session.sessionID
            })
            exportProbeFailures = exportProbeFailures.filter { probeable.contains($0.key) }
        } catch {
            processingStatusText = "保存済み録音を読み込めませんでした: \(error.localizedDescription)"
        }
    }

    func selectSavedSession(sessionID: UUID) {
        do {
            let sessionURL = try SessionDirectoryLocator(fileManager: .default)
                .resolve(sessionsRoot: paths.sessionsRoot, sessionID: sessionID)
            selectSavedSession(sessionURL: sessionURL)
        } catch {
            transcriptViewModel.setStatus("保存済み録音を選択できませんでした: \(error.localizedDescription)")
        }
    }

    func selectSavedSession(sessionURL: URL) {
        guard savedSessionOperations.select(
            sessionURL: sessionURL,
            isRecording: recordingPhase != .idle
        ) else {
            return
        }
        let summary = savedSessions.first(where: { $0.sessionURL == sessionURL })
        displayedSessionID = summary?.sessionID
        if let sessionID = summary?.sessionID { exportProbeFailures[sessionID] = nil }
        transcriptViewModel.resumeAutoFollow()
        do {
            try transcriptViewModel.update(segments: [])
        } catch {
            transcriptViewModel.setStatus("文字起こし表示を初期化できませんでした: \(error.localizedDescription)")
            return
        }
        transcriptViewModel.setStatus("保存済みの文字起こしを読み込んでいます")

        guard case .readable(let session) = summary,
              session.audioSource != nil else {
            transcriptViewModel.setStatus("保存済み音声を使えないため、文字起こしを表示できません")
            return
        }
        do {
            switch try SavedTranscriptLoader.load(sessionURL: sessionURL) {
            case .unavailable:
                transcriptViewModel.setStatus("この録音には文字起こしがありません")
            case .segments(_, let segments):
                try transcriptViewModel.update(segments: segments)
                transcriptViewModel.setStatus(
                    segments.isEmpty ? "文字起こしはありません" : "保存済み文字起こしを表示中"
                )
                Task { await probeExistingExport(sessionID: session.sessionID) }
            }
        } catch {
            transcriptViewModel.setStatus(
                "保存済み文字起こしを読み込めませんでした: \(error.localizedDescription)"
            )
        }
    }

    @discardableResult
    func chooseExportDirectory() -> Bool {
        let panel = NSOpenPanel()
        panel.title = "書き出し先フォルダを選択"
        panel.prompt = "選択"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let directory = panel.url else {
            return false
        }
        do {
            try exportDestination.save(directory: directory)
            exportDirectoryPath = exportDestination.path
            exportDestinationMessage = nil
            savedSessionOperations.resetExportDestination()
            exportProbeFailures.removeAll()
            return true
        } catch {
            exportDestinationMessage = "書き出し先フォルダを保存できませんでした: \(error.localizedDescription)"
            return false
        }
    }

    func revealExportDirectory() async {
        do {
            try await withExportDestinationAccess(exportDestination.snapshot()) { directory in
                NSWorkspace.shared.activateFileViewerSelecting([directory])
            }
            exportDestinationMessage = nil
        } catch {
            exportDestinationMessage = error.localizedDescription
        }
    }

    func revealSessionsRoot() {
        do {
            NSWorkspace.shared.activateFileViewerSelecting([try existingSessionsRoot()])
            sessionsRootMessage = nil
        } catch {
            sessionsRootMessage = error.localizedDescription
        }
    }

    func autoExportSettingDidChange() {
        let unreadable = ExportDestinationError.autoExportSettingUnreadable.errorDescription
        if exportDestinationMessage == unreadable { exportDestinationMessage = nil }
        if processingStatusText == unreadable { processingStatusText = nil }
    }

    func revealSessionFolder(sessionURL: URL) {
        do {
            NSWorkspace.shared.activateFileViewerSelecting([try existingSessionFolder(sessionURL)])
        } catch {
            processingStatusText = error.localizedDescription
        }
    }

    func existingSessionsRoot() throws -> URL {
        try Self.existingDirectory(paths.sessionsRoot, missing: .sessionsRootMissing)
    }

    func existingSessionFolder(_ sessionURL: URL) throws -> URL {
        guard let summary = savedSessions.first(where: { $0.sessionURL == sessionURL }) else {
            throw SessionFolderRevealError.notInCatalog(sessionURL.lastPathComponent)
        }
        return try Self.existingDirectory(
            summary.sessionURL,
            missing: .sessionFolderMissing(summary.sessionURL.lastPathComponent)
        )
    }

    private static func existingDirectory(_ url: URL, missing: SessionFolderRevealError) throws -> URL {
        guard try SessionFileAccess.isDirectoryIfPresent(url, relativeTo: url) == true else {
            throw missing
        }
        return url
    }

    func exportSavedSession(sessionID: UUID) async {
        guard canStartManualExport(sessionID: sessionID) else { return }
        if exportDirectoryPath == nil {
            guard chooseExportDirectory(),
                  canStartManualExport(sessionID: sessionID) else {
                return
            }
        }
        guard let session = readableSavedSession(sessionID) else { return }
        await export(session)
    }

    private func canStartManualExport(sessionID: UUID) -> Bool {
        guard !isStoppingForQuit else {
            processingStatusText = Self.quitStoppingMessage("書き出しを開始")
            return false
        }
        guard !isSessionExporting(sessionID) else {
            processingStatusText = SavedSessionOperations.exportBusyMessage
            return false
        }
        return true
    }

    func isSessionExporting(_ sessionID: UUID) -> Bool {
        savedSessionOperations.isExporting(
            sessionID: sessionID,
            processingCoordinator: processingCoordinator
        )
    }

    func readableSavedSession(_ sessionID: UUID) -> SavedSession? {
        return savedSessionOperations.readableSession(sessionID)
    }

    func revealExport(sessionID: UUID) async {
        switch sessionExports[sessionID] {
        case .exported(let result):
            do {
                try await withExportDestinationAccess(exportDestination.snapshot()) { directory in
                    NSWorkspace.shared.activateFileViewerSelecting([
                        directory.appending(path: result.folder.lastPathComponent, directoryHint: .isDirectory)
                    ])
                }
            } catch {
                savedSessionOperations.recordExportRevealFailure(
                    sessionID: sessionID, result: result, message: error.localizedDescription
                )
            }
        case .unconfirmedExport(let folder):
            do {
                try await withExportDestinationAccess(exportDestination.snapshot()) { directory in
                    NSWorkspace.shared.activateFileViewerSelecting([
                        directory.appending(path: folder.lastPathComponent, directoryHint: .isDirectory)
                    ])
                }
            } catch {
                processingStatusText = error.localizedDescription
            }
        case .exporting, .failed, nil:
            return
        }
    }

    func autoExportIfEnabled(sessionID: UUID) async {
        guard !isStoppingForQuit, exportDirectoryPath != nil else { return }
        do {
            guard try exportDestination.isAutoExportEnabled() else { return }
        } catch {
            exportDestinationMessage = error.localizedDescription
            processingStatusText = error.localizedDescription
            return
        }
        refreshSavedSessions()
        guard let session = readableSavedSession(sessionID), session.hasTranscriptRows else {
            return
        }
        switch session.processingStatus {
        case .complete, .classificationPending:
            await export(session)
        case .notProcessed, .running, .paused, .failed, .corrupted:
            break
        }
    }

    func export(_ session: SavedSession) async {
        guard !isStoppingForQuit else { return }
        if let reason = session.exportUnavailableReasonBesidesCompaction {
            processingStatusText = "書き出せませんでした: \(reason)"
            return
        }
        switch savedSessionOperations.beginExport(
            session,
            isMaintainingStorage: processingQueue.isMaintainingStorage,
            cacheable: true
        ) {
        case .alreadyExporting:
            return
        case .blocked(let message):
            processingStatusText = "書き出せませんでした: \(message)"
            return
        case .ready(let attempt):
            exportProbeFailures[session.sessionID] = nil
            let destination = Result { try exportDestination.snapshot() }
            let task = Task { await writeExport(session, attempt: attempt, destination: destination) }
            exportTasks[session.sessionID] = task
            await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        }
    }

    private func writeExport(
        _ session: SavedSession,
        attempt: SessionExportAttempt,
        destination: Result<ExportDestinationSnapshot, any Error>
    ) async {
        defer { exportTasks[session.sessionID] = nil }
        do {
            try Task.checkCancellation()
            let result = try await withExportDestinationAccess(try destination.get(), keeping: attempt) { directory in
                let writer = Task.detached {
                    let resolvedDirectory = try ExportDestinationPath.resolve(directory.path)
                    return try SessionExporter().export(session: session, to: resolvedDirectory)
                }
                return try await withTaskCancellationHandler {
                    try await writer.value
                } onCancel: { writer.cancel() }
            }
            guard savedSessionOperations.completeExport(attempt, result: result) else { return }
            processingStatusText = result.warning?.localizedDescription
                ?? "「\(result.folder.lastPathComponent)」に書き出しました"
        } catch is CancellationError {
            savedSessionOperations.cancelExport(attempt)
        } catch {
            let message = error.localizedDescription
            guard savedSessionOperations.failExport(attempt, message: message) else { return }
            processingStatusText = "書き出せませんでした: \(message)"
        }
    }

    /// Marks the session exported only when its folder holds both files and `transcript.txt` matches
    /// the current transcript; a complete folder that cannot be confirmed is shown as an earlier export.
    func probeExistingExport(sessionID: UUID) async {
        guard var destinationPath = exportDirectoryPath,
              exportProbeSession(sessionID: sessionID) != nil else {
            return
        }
        do {
            try await withExportDestinationAccess(
                exportDestination.snapshot(), didRefresh: { if let path = $0 { destinationPath = path } }
            ) { directory in
                guard exportDirectoryPath == destinationPath,
                      let session = exportProbeSession(sessionID: sessionID) else {
                    return
                }
                let folder = directory.appending(
                    path: session.sessionURL.lastPathComponent,
                    directoryHint: .isDirectory
                )
                let state: SessionExportState?
                switch SessionExportLayout.existingExport(folder: folder, session: session) {
                case .none: state = nil
                case .current: state = .exported(SessionExportResult(folder: folder, warning: nil))
                case .unconfirmed: state = .unconfirmedExport(folder: folder)
                }
                exportProbeFailures[sessionID] = nil
                if let state {
                    savedSessionOperations.recordExistingExport(state, sessionID: sessionID)
                }
            }
        } catch {
            guard exportDirectoryPath == destinationPath,
                  exportProbeSession(sessionID: sessionID) != nil else {
                return
            }
            exportProbeFailures[sessionID] = "書き出し先を確認できません: \(error.localizedDescription)"
        }
    }

    /// A stale bookmark is refreshed before `body` runs, and the displayed path and every cache tied to the old
    /// path are replaced at that moment. `attempt` is the write that targets the refreshed directory.
    private func withExportDestinationAccess<T>(
        _ snapshot: ExportDestinationSnapshot,
        keeping attempt: SessionExportAttempt? = nil,
        didRefresh: (String?) -> Void = { _ in },
        _ body: (URL) async throws -> T
    ) async throws -> T {
        try await exportDestination.withAccess(snapshot, didRefresh: { [self] in
            exportDirectoryPath = exportDestination.path
            didRefresh(exportDirectoryPath)
            savedSessionOperations.resetExportDestination(keeping: attempt)
            exportProbeFailures.removeAll()
        }, body)
    }

    private func exportProbeSession(sessionID: UUID) -> SavedSession? {
        guard !isSessionExporting(sessionID),
              !queuedProcessingSessionIDs.contains(sessionID),
              savedSessionOperations.exportState(sessionID: sessionID) == nil,
              let session = readableSavedSession(sessionID),
              session.exportUnavailableReason == nil else {
            return nil
        }
        return session
    }
}

enum SessionFolderRevealError: Error, LocalizedError, Equatable {
    case sessionsRootMissing
    case sessionFolderMissing(String)
    case notInCatalog(String)

    var errorDescription: String? {
        switch self {
        case .sessionsRootMissing:
            "録音データのフォルダがまだありません"
        case .sessionFolderMissing(let name):
            "録音データのフォルダ「\(name)」が見つかりません"
        case .notInCatalog(let name):
            "保存済み録音の一覧にないフォルダ「\(name)」は Finder で表示できません"
        }
    }
}
