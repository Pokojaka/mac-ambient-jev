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

public enum SessionExportStart: Sendable, Equatable {
    case alreadyExporting
    case blocked(String)
    case ready(SessionExportAttempt)
}

public struct SavedSessionOperations: Sendable {
    public private(set) var sessions: [SavedSessionSummary] = []
    public private(set) var selectedSessionURL: URL?
    public private(set) var exports: [UUID: SessionExportState] = [:]
    private var exportAttempts: [UUID: SessionExportAttempt] = [:]

    public init() {}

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

    public mutating func resetExportDestination() {
        exports = [:]
        exportAttempts = [:]
    }

    /// Drops the session's export state and any export in flight: a new generation replaces
    /// the transcript the export was made from, so the export no longer describes the session.
    public mutating func forgetExport(sessionID: UUID) {
        exports[sessionID] = nil
        exportAttempts[sessionID] = nil
    }

    public mutating func beginExport(
        _ session: SavedSession,
        isMaintainingStorage: Bool
    ) -> SessionExportStart {
        guard exports[session.sessionID] != .exporting else {
            return .alreadyExporting
        }
        if isMaintainingStorage, case .recordedPCM = session.audioSource {
            let message = "保存済み録音の音声を整理しています。整理が終わってから書き出してください"
            exports[session.sessionID] = .failed(message)
            return .blocked(message)
        }
        let attempt = SessionExportAttempt(
            sessionID: session.sessionID,
            id: UUID()
        )
        exportAttempts[session.sessionID] = attempt
        exports[session.sessionID] = .exporting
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

    private mutating func finishExport(_ attempt: SessionExportAttempt, state: SessionExportState) -> Bool {
        guard exportAttempts[attempt.sessionID] == attempt else { return false }
        exportAttempts[attempt.sessionID] = nil
        exports[attempt.sessionID] = state
        return true
    }

    public mutating func recordExportRevealFailure(sessionID: UUID, result: SessionExportResult, message: String) {
        guard exports[sessionID] == .exported(result) else {
            return
        }
        exports[sessionID] = .failed(message)
    }

    public mutating func recordExistingExport(_ state: SessionExportState, sessionID: UUID) {
        guard exports[sessionID] == nil else {
            return
        }
        exports[sessionID] = state
    }
}
