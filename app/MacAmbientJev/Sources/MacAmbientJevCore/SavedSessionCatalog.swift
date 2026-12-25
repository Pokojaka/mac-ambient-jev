import Foundation

public enum SavedSessionSelectionPolicy {
    public static func canSelect(isRecording: Bool) -> Bool {
        !isRecording
    }
}

public enum SavedSessionDisplayText {
    /// A recording's length: floored, `MM:SS` under an hour and `H:MM:SS` from an hour.
    public static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "不明" }
        let floored = max(0, seconds.rounded(.down))
        guard floored < Double(Int.max) else { return "不明" }
        let total = Int(floored)
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let remainingSeconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
        }
        return String(format: "%02d:%02d", minutes, remainingSeconds)
    }
}

/// The state of the results derived from the source audio.
public enum SavedSessionProcessingStatus: Sendable, Equatable {
    case notProcessed
    case running
    /// Processing stopped for heat and resumes from the oldest unfinished segment.
    case paused
    case complete
    case classificationPending
    case failed(String?)
    /// `processing_metadata.json` cannot be read. The source audio may still be intact.
    case corrupted(String)
}

/// The source audio of a session whose manifest is readable.
public enum SavedSessionAudio: Sendable, Equatable {
    case available(SessionAudioSource)
    /// A recording that captured no audio.
    case missing
    /// The source audio exists but cannot be resolved; the reason is shown to the user.
    case unreadable(String)
}

public enum SavedSessionDuration: Sendable, Equatable {
    case seconds(Double)
    /// No audio timeline to measure: no recorded audio, unusable audio, or an import whose
    /// timeline has not been built.
    case unknown
    /// The stored timeline coordinates are invalid.
    case unreadable(String)
}

public struct SavedSessionReprocessGate: Sendable {
    private var activeSessionIDs: Set<UUID> = []

    public init() {}

    public var sessionIDs: Set<UUID> { activeSessionIDs }

    @discardableResult
    public mutating func claim(_ sessionID: UUID) -> Bool {
        activeSessionIDs.insert(sessionID).inserted
    }

    public mutating func release(_ sessionID: UUID) {
        activeSessionIDs.remove(sessionID)
    }
}

/// A saved session whose manifest is readable.
public struct SavedSession: Sendable, Equatable, Identifiable {
    public let sessionID: UUID
    public let sessionURL: URL
    public let createdAt: Date
    public let source: SessionSource
    public let duration: SavedSessionDuration
    public let audio: SavedSessionAudio
    /// True when the published transcript has at least one row with display text, the rows the screen and `transcript.txt` show.
    public let hasTranscriptRows: Bool
    public let processingStatus: SavedSessionProcessingStatus

    public var id: UUID { sessionID }

    public var audioSource: SessionAudioSource? {
        guard case .available(let source) = audio else { return nil }
        return source
    }

    public init(
        sessionID: UUID,
        sessionURL: URL,
        createdAt: Date,
        source: SessionSource,
        duration: SavedSessionDuration,
        audio: SavedSessionAudio,
        hasTranscriptRows: Bool,
        processingStatus: SavedSessionProcessingStatus
    ) {
        self.sessionID = sessionID
        self.sessionURL = sessionURL
        self.createdAt = createdAt
        self.source = source
        self.duration = duration
        self.audio = audio
        self.hasTranscriptRows = hasTranscriptRows
        self.processingStatus = processingStatus
    }
}

/// One folder in the saved-session list. Invalid names, unreadable manifests,
/// and ambiguous manifest identities remain individually addressable by URL.
public enum SavedSessionSummary: Sendable, Equatable, Identifiable {
    case readable(SavedSession)
    case unreadable(sessionURL: URL, sessionID: UUID?, reason: String)

    public var sessionID: UUID? {
        switch self {
        case .readable(let session): session.sessionID
        case .unreadable(_, let sessionID, _): sessionID
        }
    }

    public var sessionURL: URL {
        switch self {
        case .readable(let session): session.sessionURL
        case .unreadable(let sessionURL, _, _): sessionURL
        }
    }

    public var id: URL { sessionURL }

    public var audioSource: SessionAudioSource? {
        guard case .readable(let session) = self else { return nil }
        return session.audioSource
    }

    /// Reprocessing needs only a readable manifest and available source audio,
    /// even when the derived results are corrupted.
    public var canReprocess: Bool { audioSource != nil }
}

/// The published transcript of one saved session, read from a single snapshot of its event log.
public struct SavedSessionTranscript: Sendable, Equatable {
    public let summary: SavedSessionSummary
    /// The rows the screen and `transcript.txt` show. Empty unless the summary is readable.
    public let rows: [LiveTranscriptRow]
    /// The complete log lines the rows were built from, or nil when the log could not be read. A completion
    /// check of the same transcript uses these lines, not a second read.
    public let eventLines: [Data]?
}

public struct SavedSessionCatalog {
    private let fileManager: FileManager
    private let logAccess: EventLogAccess

    public init(fileManager: FileManager, logAccess: EventLogAccess = .locked) {
        self.fileManager = fileManager
        self.logAccess = logAccess
    }

    /// One session's summary and transcript rows from a single read of its event log, so the state
    /// and the rows always describe the same generation.
    public func transcript(sessionsRoot: URL, sessionID: UUID) throws -> SavedSessionTranscript {
        let entries = try SessionDirectoryInventory.read(sessionsRoot: sessionsRoot, fileManager: fileManager)
        let matches = entries.filter { entry in
            guard case .success(let manifest) = entry.manifest else { return false }
            return manifest.sessionID == sessionID
        }
        guard let entry = matches.first else { throw SessionDirectoryLookupError.notFound(sessionID) }
        let manifest = try entry.manifest.get()
        // The same unreadable verdict `list` gives a folder with a duplicate ID or an invalid name.
        do {
            if matches.count > 1 {
                throw SessionDirectoryLookupError.multipleMatches(sessionID: sessionID, folders: matches.map(\.url))
            }
            try SessionFolderName.validate(entry.url.lastPathComponent, manifest: manifest)
        } catch {
            return SavedSessionTranscript(
                summary: .unreadable(sessionURL: entry.url, sessionID: sessionID, reason: error.localizedDescription),
                rows: [], eventLines: nil
            )
        }
        return inspect(layout: SessionLayout(sessionURL: entry.url), manifest: manifest)
    }

    /// Whether `list` would return anything, without opening any session.
    public func hasSessions(sessionsRoot: URL) throws -> Bool {
        guard try SessionFileAccess.isDirectoryIfPresent(sessionsRoot, relativeTo: sessionsRoot) == true else {
            return false
        }
        return try SessionFileAccess.contentsOfDirectory(sessionsRoot, relativeTo: sessionsRoot).contains {
            try SessionFileAccess.isDirectoryIfPresent($0, relativeTo: sessionsRoot) == true
        }
    }

    public func list(sessionsRoot: URL) throws -> [SavedSessionSummary] {
        try mapSessions(sessionsRoot: sessionsRoot) { $0.summary }
    }

    public func mapSessions<Output>(
        sessionsRoot: URL, _ transform: (SavedSessionTranscript) -> Output
    ) throws -> [Output] {
        guard try SessionFileAccess.isDirectoryIfPresent(sessionsRoot, relativeTo: sessionsRoot) == true else {
            return []
        }

        let entries = try SessionDirectoryInventory.read(sessionsRoot: sessionsRoot, fileManager: fileManager)
        let duplicates = SessionDirectoryInventory.duplicateFolders(in: entries)
        func snapshot(_ entry: SessionDirectoryInventory) -> SavedSessionTranscript {
            let manifest: SessionManifest
            do {
                manifest = try entry.manifest.get()
            } catch {
                return SavedSessionTranscript(
                    summary: .unreadable(sessionURL: entry.url, sessionID: nil, reason: error.localizedDescription),
                    rows: [], eventLines: nil
                )
            }
            do {
                if let folders = duplicates[manifest.sessionID] {
                    throw SessionDirectoryLookupError.multipleMatches(sessionID: manifest.sessionID, folders: folders)
                }
                try SessionFolderName.validate(entry.url.lastPathComponent, manifest: manifest)
            } catch {
                return SavedSessionTranscript(
                    summary: .unreadable(sessionURL: entry.url, sessionID: manifest.sessionID, reason: error.localizedDescription),
                    rows: [], eventLines: nil
                )
            }
            return inspect(layout: SessionLayout(sessionURL: entry.url), manifest: manifest)
        }
        var mapped = entries.map { entry in
            let inspected = snapshot(entry)
            return (summary: inspected.summary, output: transform(inspected))
        }

        mapped.sort { lhs, rhs in
            switch (lhs.summary, rhs.summary) {
            case let (.readable(left), .readable(right)) where left.createdAt != right.createdAt:
                return left.createdAt > right.createdAt
            case (.readable, .unreadable):
                return true
            case (.unreadable, .readable):
                return false
            default:
                return lhs.summary.sessionURL.lastPathComponent < rhs.summary.sessionURL.lastPathComponent
            }
        }
        return mapped.map(\.output)
    }

    private func inspect(
        layout: SessionLayout, manifest: SessionManifest
    ) -> SavedSessionTranscript {
        let audio = self.audio(layout: layout, manifest: manifest)
        var eventLines: [Data]?
        func result(
            _ rows: [LiveTranscriptRow], _ processingStatus: SavedSessionProcessingStatus
        ) -> SavedSessionTranscript {
            SavedSessionTranscript(
                summary: readableSummary(
                    layout: layout, manifest: manifest, audio: audio,
                    hasTranscriptRows: !rows.isEmpty, processingStatus: processingStatus
                ),
                rows: rows, eventLines: eventLines
            )
        }
        let metadata: ProcessingMetadata?
        let stored: StoredTranscriptEvents?
        do {
            metadata = try ProcessingMetadataStore(sessionURL: layout.sessionURL).load()
            let reader = EventLogTranscriptReader(access: logAccess)
            let lines = try reader.recoveredLines(eventsURL: layout.eventsURL)
            eventLines = lines
            stored = try reader.read(lines: lines, sessionID: manifest.sessionID)
        } catch {
            return result([], .corrupted(error.localizedDescription))
        }

        guard let stored else {
            return result([], metadata == nil
                ? .notProcessed
                : .corrupted(ProcessingLogStateError.missingGeneration.localizedDescription))
        }

        let currentMetadata = metadata.flatMap {
            $0.generationID == stored.state.generation.id ? $0 : nil
        }
        let processingStatus = status(for: currentMetadata, stored: stored)
        do {
            let rows = try LiveTranscriptProjection().rows(
                for: TranscriptMaterializer(sampleRate: stored.state.generation.sampleRate)
                    .materialize(events: stored.events, activeRuns: stored.state.runs)
            )
            return result(rows, processingStatus)
        } catch {
            return result([], .corrupted(error.localizedDescription))
        }
    }

    private func readableSummary(
        layout: SessionLayout,
        manifest: SessionManifest,
        audio: SavedSessionAudio,
        hasTranscriptRows: Bool,
        processingStatus: SavedSessionProcessingStatus
    ) -> SavedSessionSummary {
        .readable(SavedSession(
            sessionID: manifest.sessionID,
            sessionURL: layout.sessionURL,
            createdAt: manifest.createdAt,
            source: manifest.source,
            duration: duration(audio: audio),
            audio: audio,
            hasTranscriptRows: hasTranscriptRows,
            processingStatus: processingStatus
        ))
    }

    private func audio(layout: SessionLayout, manifest: SessionManifest) -> SavedSessionAudio {
        do {
            guard let source = try layout.audioSource(for: manifest) else { return .missing }
            return .available(source)
        } catch let error as SessionAudioSourceError {
            return .unreadable(error.localizedDescription)
        } catch {
            return .unreadable("保存済み音声を読めません: \(error.localizedDescription)")
        }
    }

    private func duration(audio: SavedSessionAudio) -> SavedSessionDuration {
        guard case .available(let source) = audio else { return .unknown }
        do {
            guard let timeline = try source.timeline else { return .unknown }
            return .seconds(timeline.durationSeconds)
        } catch {
            return .unreadable("音声の長さを読めません: \(error.localizedDescription)")
        }
    }

    private func status(
        for metadata: ProcessingMetadata?,
        stored: StoredTranscriptEvents
    ) -> SavedSessionProcessingStatus {
        if stored.state.hasUnresolvedASRFailure {
            return .failed(metadata?.failureReason)
        }
        switch metadata?.state {
        case .running:
            return .running
        case .paused:
            return .paused
        case .complete:
            guard stored.state.recognitionCompleted else {
                return .corrupted(ProcessingLogStateError.incompleteRecognition.localizedDescription)
            }
            return stored.pendingDecisions.pendingTargets.isEmpty ? .complete : .classificationPending
        case .failed:
            return .failed(metadata?.failureReason)
        case nil:
            return .running
        }
    }
}
