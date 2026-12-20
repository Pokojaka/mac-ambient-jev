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
    func refreshSavedSessions() {
        do {
            try savedSessionOperations.refresh(sessionsRoot: paths.sessionsRoot)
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
            return true
        } catch {
            exportDestinationMessage = "書き出し先フォルダを保存できませんでした: \(error.localizedDescription)"
            return false
        }
    }

    func revealExportDirectory() async {
        do {
            try await exportDestination.withAccess { directory in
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
        guard exportDirectoryPath != nil || chooseExportDirectory(),
              let session = readableSavedSession(sessionID) else {
            return
        }
        await export(session)
    }

    func readableSavedSession(_ sessionID: UUID) -> SavedSession? {
        return savedSessionOperations.readableSession(sessionID)
    }

    func revealExport(sessionID: UUID) async {
        switch sessionExports[sessionID] {
        case .exported(let result):
            do {
                try await exportDestination.withAccess { _ in
                    NSWorkspace.shared.activateFileViewerSelecting([result.folder])
                }
            } catch {
                savedSessionOperations.recordExportRevealFailure(
                    sessionID: sessionID, result: result, message: error.localizedDescription
                )
            }
        case .unconfirmedExport(let folder):
            do {
                try await exportDestination.withAccess { _ in
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                }
            } catch {
                processingStatusText = error.localizedDescription
            }
        case .exporting, .failed, nil:
            return
        }
    }

    func autoExportIfEnabled(sessionID: UUID) async {
        guard exportDirectoryPath != nil else { return }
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
        let attempt: SessionExportAttempt
        switch savedSessionOperations.beginExport(
            session,
            isMaintainingStorage: processingQueue.isMaintainingStorage
        ) {
        case .alreadyExporting:
            return
        case .blocked(let message):
            processingStatusText = "書き出せませんでした: \(message)"
            return
        case .ready(let started):
            attempt = started
        }
        do {
            let result = try await exportDestination.withAccess { directory in
                try await Task.detached {
                    try SessionExporter().export(
                        session: session,
                        to: directory
                    )
                }.value
            }
            guard savedSessionOperations.completeExport(attempt, result: result) else { return }
            processingStatusText = result.warning?.localizedDescription
                ?? "「\(result.folder.lastPathComponent)」に書き出しました"
        } catch {
            let message = error.localizedDescription
            guard savedSessionOperations.failExport(attempt, message: message) else { return }
            processingStatusText = "書き出せませんでした: \(message)"
        }
    }

    /// Marks the session exported only when its folder holds both files and `transcript.txt` matches
    /// the current transcript; a complete folder that cannot be confirmed is shown as an earlier export.
    func probeExistingExport(sessionID: UUID) async {
        guard sessionExports[sessionID] == nil,
              !queuedProcessingSessionIDs.contains(sessionID),
              exportDirectoryPath != nil,
              let session = readableSavedSession(sessionID),
              let audioSource = session.audioSource else {
            return
        }
        let folderName = session.sessionURL.lastPathComponent
        let state: SessionExportState?
        let probeFailure: String?
        do {
            let existing = try await exportDestination.withAccess { directory -> SessionExportState? in
                let folder = directory.appending(path: folderName, directoryHint: .isDirectory)
                switch SessionExportLayout.existingExport(folder: folder, session: session) {
                case .none: return nil
                case .current: return .exported(SessionExportResult(folder: folder, warning: nil))
                case .unconfirmed: return .unconfirmedExport(folder: folder)
                }
            }
            state = existing
            probeFailure = nil
        } catch {
            state = nil
            probeFailure = "書き出し先を確認できません: \(error.localizedDescription)"
        }
        exportProbeFailures[sessionID] = probeFailure
        if let state {
            savedSessionOperations.recordExistingExport(state, sessionID: sessionID)
        }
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
