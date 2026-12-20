import Foundation
import MacAmbientJevCore

public enum SessionExportState: Sendable, Equatable {
    case exporting
    case exported(SessionExportResult)
    /// Complete export files exist, but they are not confirmed to match the current transcript.
    case unconfirmedExport(folder: URL)
    case failed(String)
}

public struct SessionExportAttempt: Sendable, Equatable {
    fileprivate let sessionID: UUID
    fileprivate let id: UUID
}

private enum ExportWrite: Sendable {
    case cacheable(SessionExportAttempt)
    case discarded(SessionExportAttempt)

    var attempt: SessionExportAttempt {
        switch self {
        case .cacheable(let attempt), .discarded(let attempt): attempt
        }
    }
}

public enum SessionExportStart: Sendable, Equatable {
    case alreadyExporting
    case blocked(String)
    case ready(SessionExportAttempt)
}

public struct SavedSessionOperations: Sendable {
    public private(set) var sessions: [SavedSessionSummary] = []
    public private(set) var selectedSessionURL: URL?
    private var exportResults: [UUID: SessionExportState] = [:]
    private var exportWrites: [UUID: ExportWrite] = [:]

    public var exports: [UUID: SessionExportState] {
        var states = exportResults
        for sessionID in exportWrites.keys { states[sessionID] = .exporting }
        return states
    }

    public var hasActiveExport: Bool { !exportWrites.isEmpty }

    public static let exportBusyMessage = "このセッションは書き出し中です"
    public static let reprocessWhileExportingMessage = "このセッションは書き出し中のため再処理できません"

    public init() {}

    public func exportState(sessionID: UUID) -> SessionExportState? {
        exportWrites[sessionID] == nil ? exportResults[sessionID] : .exporting
    }

    @MainActor public func isExporting(
        sessionID: UUID,
        processingCoordinator: SessionProcessingCoordinator
    ) -> Bool {
        exportWrites[sessionID] != nil || processingCoordinator.isAutoExporting(sessionID: sessionID)
    }

    public mutating func replaceSessions(_ sessions: [SavedSessionSummary]) {
        self.sessions = sessions
    }

    public mutating func refresh(sessionsRoot: URL) throws {
        sessions = try SavedSessionCatalog(fileManager: .default).list(sessionsRoot: sessionsRoot)
    }

    @discardableResult
    public mutating func select(sessionURL: URL, isRecording: Bool) -> Bool {
        guard SavedSessionSelectionPolicy.canSelect(isRecording: isRecording) else {
            return false
        }
        selectedSessionURL = sessionURL
        return true
    }

    public mutating func clearSelection() {
        selectedSessionURL = nil
    }

    public func readableSession(_ id: UUID) -> SavedSession? {
        let matches = sessions.filter { $0.sessionID == id }
        guard matches.count == 1, case .readable(let session) = matches[0] else {
            return nil
        }
        return session
    }

    /// Drops every cached result and stops caching every running write, except `keeping`: the write that already
    /// targets the new destination.
    public mutating func resetExportDestination(keeping attempt: SessionExportAttempt? = nil) {
        exportResults.removeAll()
        exportWrites = exportWrites.mapValues { $0.attempt == attempt ? $0 : .discarded($0.attempt) }
    }

    /// Drops the cached results of finished exports and probes; running writes stay tracked.
    public mutating func clearExportResults() {
        exportResults.removeAll()
    }

    public mutating func forgetExport(sessionID: UUID) {
        exportResults[sessionID] = nil
        if let write = exportWrites[sessionID] {
            exportWrites[sessionID] = .discarded(write.attempt)
        }
    }

    public mutating func beginExport(
        _ session: SavedSession,
        isMaintainingStorage: Bool,
        cacheable: Bool
    ) -> SessionExportStart {
        guard exportWrites[session.sessionID] == nil else {
            return .alreadyExporting
        }
        if isMaintainingStorage, case .recordedPCM = session.audioSource {
            let message = "保存済み録音の音声を整理しています。整理が終わってから書き出してください"
            if cacheable {
                exportResults[session.sessionID] = .failed(message)
            }
            return .blocked(message)
        }
        let attempt = SessionExportAttempt(
            sessionID: session.sessionID,
            id: UUID()
        )
        if cacheable {
            exportResults[session.sessionID] = nil
            exportWrites[session.sessionID] = .cacheable(attempt)
        } else {
            exportWrites[session.sessionID] = .discarded(attempt)
        }
        return .ready(attempt)
    }

    @discardableResult
    public mutating func completeExport(_ attempt: SessionExportAttempt, result: SessionExportResult) -> Bool {
        finishExport(attempt, state: .exported(result))
    }

    @discardableResult
    public mutating func failExport(_ attempt: SessionExportAttempt, message: String) -> Bool {
        finishExport(attempt, state: .failed(message))
    }

    public mutating func cancelExport(_ attempt: SessionExportAttempt) {
        _ = finishExport(attempt, state: nil)
    }

    private mutating func finishExport(_ attempt: SessionExportAttempt, state: SessionExportState?) -> Bool {
        guard let write = exportWrites[attempt.sessionID], write.attempt == attempt else { return false }
        exportWrites[attempt.sessionID] = nil
        guard case .cacheable = write, let state else { return false }
        exportResults[attempt.sessionID] = state
        return true
    }

    public mutating func recordExportRevealFailure(sessionID: UUID, result: SessionExportResult, message: String) {
        guard exportResults[sessionID] == .exported(result) else {
            return
        }
        exportResults[sessionID] = .failed(message)
    }

    public mutating func recordExistingExport(_ state: SessionExportState, sessionID: UUID) {
        precondition(state != .exporting, "An export probe cannot report an in-flight write")
        guard exportWrites[sessionID] == nil, exportResults[sessionID] == nil else {
            return
        }
        exportResults[sessionID] = state
    }
}
