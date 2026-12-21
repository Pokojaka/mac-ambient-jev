import Foundation
import MacAmbientJevCore

/// Version of the JSON on stdout. Any change to a key, a type or the meaning of a value raises it.
let readSessionsSchemaVersion = 1

/// The state names of the store. `running` covers both an active recording and processing: the files
/// do not tell them apart, only the app or engine process knows.
enum ReadSessionState: String, Encodable {
    case notProcessed = "not_processed"
    case running
    case paused
    case failed
    case complete
    case classificationPending = "classification_pending"
    case corrupted
    case unreadable

    /// Whether the transcript is final: the same rule the app uses to export a session.
    var hasFinalTranscript: Bool {
        switch self {
        case .complete, .classificationPending: true
        case .notProcessed, .running, .paused, .failed, .corrupted, .unreadable: false
        }
    }

    init(_ status: SavedSessionProcessingStatus) {
        switch status {
        case .notProcessed: self = .notProcessed
        case .running: self = .running
        case .paused: self = .paused
        case .complete: self = .complete
        case .classificationPending: self = .classificationPending
        case .failed: self = .failed
        case .corrupted: self = .corrupted
        }
    }
}

/// A final transcript always carries the log lines it was built from; their absence is a programming error.
enum SessionStateReportError: Error { case missingEventLines }

struct SessionStateReport {
    let state: ReadSessionState
    /// The failure reason or the reason the derived results or the folder cannot be read.
    let detail: String?

    /// For `sessions`: each readable session's log is read once for its completion check.
    init(_ summary: SavedSessionSummary) {
        self.init(summary, eventLines: { session in
            try EventLogTranscriptReader(access: .lockFree).recoveredLines(
                eventsURL: SessionLayout(sessionURL: session.sessionURL).eventsURL
            )
        })
    }

    /// For `transcript`: the completion check uses the lines the rows were built from.
    init(_ transcript: SavedSessionTranscript) {
        self.init(transcript.summary, eventLines: { _ in
            guard let lines = transcript.eventLines else { throw SessionStateReportError.missingEventLines }
            return lines
        })
    }

    private init(_ summary: SavedSessionSummary, eventLines: (SavedSession) throws -> [Data]) {
        switch summary {
        case .unreadable(_, _, let reason):
            state = .unreadable
            detail = reason
        case .readable(let session):
            let status = ReadSessionState(session.processingStatus)
            if status.hasFinalTranscript, let failure = Self.completionFailure(session, eventLines: eventLines) {
                state = .corrupted
                detail = failure
                return
            }
            state = status
            switch session.processingStatus {
            case .failed(let reason): detail = reason
            case .corrupted(let reason): detail = reason
            case .notProcessed, .running, .paused, .complete, .classificationPending: detail = nil
            }
        }
    }

    /// The app exports a finished session only when its log passes `validateCompletion` against the whole
    /// saved audio timeline; a transcript the export would refuse is not final.
    private static func completionFailure(
        _ session: SavedSession, eventLines: (SavedSession) throws -> [Data]
    ) -> String? {
        let source: SessionAudioSource
        switch session.audio {
        case .available(let available): source = available
        case .missing: return "保存済み音声がないため、文字起こしの完了を検証できません"
        case .unreadable(let reason): return "\(reason)。文字起こしの完了を検証できません"
        }
        do {
            guard let timeline = try source.timeline else {
                return "音声の長さが分からないため、文字起こしの完了を検証できません"
            }
            _ = try EventLogTranscriptReader(access: .lockFree).validateCompletion(
                lines: eventLines(session),
                sessionID: session.sessionID,
                frameCount: timeline.committedFrames
            )
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

struct SessionsOutput: Encodable {
    let schema = readSessionsSchemaVersion
    let sessions: [SessionEntry]

    init(_ summaries: [SavedSessionSummary]) {
        sessions = summaries.map(SessionEntry.init)
    }
}

struct SessionEntry: Encodable {
    let folder: String
    let sessionID: String?
    let createdAt: Date?
    let source: SourceEntry?
    let durationSeconds: Double?
    /// Why the audio or its length cannot be read.
    let audioError: String?
    let state: ReadSessionState
    let detail: String?
    let hasTranscript: Bool?

    init(_ summary: SavedSessionSummary) {
        folder = summary.sessionURL.lastPathComponent
        let report = SessionStateReport(summary)
        state = report.state
        detail = report.detail
        switch summary {
        case .unreadable(_, let sessionID, _):
            self.sessionID = sessionID.map(wireSessionID)
            createdAt = nil
            source = nil
            durationSeconds = nil
            audioError = nil
            hasTranscript = nil
        case .readable(let session):
            sessionID = wireSessionID(session.sessionID)
            createdAt = session.createdAt
            source = SourceEntry(session.source)
            hasTranscript = report.state == .corrupted ? false : session.hasTranscriptRows
            switch session.duration {
            case .seconds(let seconds):
                durationSeconds = seconds
                audioError = nil
            case .unknown:
                durationSeconds = nil
                audioError = Self.audioReason(session.audio)
            case .unreadable(let reason):
                durationSeconds = nil
                audioError = reason
            }
        }
    }

    private static func audioReason(_ audio: SavedSessionAudio) -> String? {
        if case .unreadable(let reason) = audio { return reason }
        return nil
    }

    private enum CodingKeys: String, CodingKey {
        case folder
        case sessionID = "session_id"
        case createdAt = "created_at"
        case source
        case durationSeconds = "duration_seconds"
        case audioError = "audio_error"
        case state
        case detail
        case hasTranscript = "has_transcript"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(folder, forKey: .folder)
        try container.encode(sessionID, forKey: .sessionID)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(source, forKey: .source)
        try container.encode(durationSeconds, forKey: .durationSeconds)
        try container.encode(audioError, forKey: .audioError)
        try container.encode(state, forKey: .state)
        try container.encode(detail, forKey: .detail)
        try container.encode(hasTranscript, forKey: .hasTranscript)
    }
}

struct SourceEntry: Encodable {
    let kind: String
    let captureSource: String?
    let originalFilename: String?

    init(_ source: SessionSource) {
        switch source {
        case .recording(let capture):
            kind = "recording"
            captureSource = capture.rawValue
            originalFilename = nil
        case .imported(let filename):
            kind = "imported"
            captureSource = nil
            originalFilename = filename
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case captureSource = "capture_source"
        case originalFilename = "original_filename"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(captureSource, forKey: .captureSource)
        try container.encode(originalFilename, forKey: .originalFilename)
    }
}

struct TranscriptOutput: Encodable {
    let schema = readSessionsSchemaVersion
    let sessionID: String
    let state: ReadSessionState
    let lines: [TranscriptLine]

    init(sessionID: UUID, state: ReadSessionState, rows: [LiveTranscriptRow]) {
        self.sessionID = wireSessionID(sessionID)
        self.state = state
        lines = rows.map(TranscriptLine.init)
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case sessionID = "session_id"
        case state
        case lines
    }
}

struct TranscriptLine: Encodable {
    let startMilliseconds: Int64
    let endMilliseconds: Int64
    let text: String

    init(_ row: LiveTranscriptRow) {
        startMilliseconds = row.startMilliseconds
        endMilliseconds = row.endMilliseconds
        text = row.text
    }

    private enum CodingKeys: String, CodingKey {
        case startMilliseconds = "start_ms"
        case endMilliseconds = "end_ms"
        case text
    }
}

func wireSessionID(_ id: UUID) -> String {
    id.uuidString.lowercased()
}
