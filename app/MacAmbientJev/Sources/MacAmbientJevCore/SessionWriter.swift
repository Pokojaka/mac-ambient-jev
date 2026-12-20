import Foundation
#if os(Windows)
import CWindowsSession
#endif

public protocol SessionEventAppending: Sendable {
    @discardableResult
    func append<Payload: Codable & Sendable>(
        _ draft: EventDraft<Payload>
    ) async throws -> EventEnvelope<Payload>
}

public protocol DecisionEventWriting: SessionEventAppending {
    var eventsURL: URL { get }

    /// Appends the event selecting a replacement decision pair, failing with
    /// `DecisionEnrichmentError.selectionConflict` and writing nothing when the log's selected pair
    /// is no longer `selection.previous`.
    func appendSelection(_ selection: DecisionRunReplacement, sessionID: UUID) async throws

    @discardableResult
    func appendFailedRetryCompletion(
        _ draft: EventDraft<ProcessingRunCompletedPayload>
    ) async throws -> EventEnvelope<ProcessingRunCompletedPayload>
}

public actor SessionWriter: DecisionEventWriting {
    public let sessionURL: URL
    public let eventsURL: URL
    private var knownLogSize: UInt64
    private var lastEventSequence: UInt64

    public init(sessionURL: URL) throws {
        self.sessionURL = sessionURL
        self.eventsURL = sessionURL.appending(path: "events.jsonl")

        try SessionFileAccess.createDirectory(sessionURL, relativeTo: sessionURL)

        let handle = try Self.lockedHandle(eventsURL, create: true)
        defer { try? handle.close() }
        (knownLogSize, lastEventSequence) = try Self.recover(handle)
    }

    private static func lockedHandle(_ url: URL, create: Bool = false, writable: Bool = true) throws -> FileHandle {
        let handle = try SessionFileAccess.openHandle(url, relativeTo: url.deletingLastPathComponent(), writable: writable, create: create)
        #if os(Windows)
        let code = msj_lock(handle._handle)
        guard code == 0 else {
            try? handle.close()
            throw NSError(domain: "NSWin32ErrorDomain", code: Int(code))
        }
        #else
        guard flock(handle.fileDescriptor, LOCK_EX) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            try? handle.close()
            throw POSIXError(code)
        }
        #endif
        return handle
    }

    /// Freezes bytes only after an in-flight append has synchronized and released its lock.
    /// This is read-only: unlike writer recovery, it never trims a damaged tail.
    public static func readDurableLog(eventsURL: URL) throws -> Data {
        let handle = try lockedHandle(eventsURL, writable: false)
        defer { try? handle.close() }
        return try validatedLog(handle)
    }

    /// Reads the log without taking the writer's file lock, for readers that must never delay or block
    /// the app or engine. An append that is still in flight leaves an incomplete last line, which is an
    /// error exactly as in `readDurableLog`; the bytes are never trimmed or completed.
    public static func readLogWithoutLock(eventsURL: URL) throws -> Data {
        let handle = try SessionFileAccess.openHandle(eventsURL, relativeTo: eventsURL.deletingLastPathComponent())
        defer { try? handle.close() }
        return try validatedLog(handle)
    }

    private static func validatedLog(_ handle: FileHandle) throws -> Data {
        try handle.seek(toOffset: 0)
        let data = try handle.readToEnd() ?? Data()
        let recovered = try SessionRecovery.recoverJSONL(data)
        guard !recovered.droppedIncompleteTail else {
            throw EventLogTranscriptReaderError.unreadableLine(index: recovered.lines.count)
        }
        _ = try EventLogLine.decode(recovered.lines)
        return data
    }

    private static func recover(_ handle: FileHandle) throws -> (UInt64, UInt64) {
        try handle.seek(toOffset: 0)
        let data = try handle.readToEnd() ?? Data()
        let recovered = try SessionRecovery.recoverJSONL(data)
        // Validate every envelope header and sequence without decoding prior-run payloads.
        _ = try EventLogLine.decode(recovered.lines)
        var size = UInt64(data.count)
        if recovered.droppedIncompleteTail {
            size = UInt64(data.lastIndex(of: 0x0A).map { $0 - data.startIndex + 1 } ?? 0)
            try handle.truncate(atOffset: size)
            try handle.synchronize()
        } else if let last = data.last, last != 0x0A {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([0x0A]))
            try handle.synchronize()
            size += 1
        }
        return (size, recovered.lastEventSequence ?? 0)
    }

    /// One event line as the log stores it, without the trailing newline.
    static func encode<Payload: Codable & Sendable>(_ envelope: EventEnvelope<Payload>) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(envelope)
    }

    @discardableResult
    public func append<Payload: Codable & Sendable>(
        _ draft: EventDraft<Payload>
    ) throws -> EventEnvelope<Payload> {
        try append(draft, checkingCancellation: true)
    }

    @discardableResult
    public func appendFailedRetryCompletion(
        _ draft: EventDraft<ProcessingRunCompletedPayload>
    ) async throws -> EventEnvelope<ProcessingRunCompletedPayload> {
        precondition(!draft.payload.succeeded)
        return try append(draft, checkingCancellation: false)
    }

    /// Selects a replacement decision pair only while the log still selects `selection.previous`; the
    /// check and the write share one file lock. Cancellation never interrupts it.
    public func appendSelection(_ selection: DecisionRunReplacement, sessionID: UUID) async throws {
        try append(selection.selectionEvent(sessionID: sessionID), checkingCancellation: false) { handle in
            try handle.seek(toOffset: 0)
            let data = try handle.readToEnd() ?? Data()
            try handle.seekToEnd()
            let lines = try EventLogLine.decode(SessionRecovery.recoverJSONL(data).lines)
            guard let current = try GenerationEventLog(lines: lines, sessionID: sessionID),
                  current.generation.id == selection.generationID,
                  current.runs.clauseBoundary == selection.previous?.boundary,
                  current.runs.contentPriority == selection.previous?.priority else {
                throw DecisionEnrichmentError.selectionConflict
            }
        }
    }

    private func append<Payload: Codable & Sendable>(
        _ draft: EventDraft<Payload>,
        checkingCancellation: Bool,
        beforeWriting verify: ((FileHandle) throws -> Void)? = nil
    ) throws -> EventEnvelope<Payload> {
        if checkingCancellation { try Task.checkCancellation() }
        let handle = try Self.lockedHandle(eventsURL)
        defer { try? handle.close() }
        if try handle.seekToEnd() != knownLogSize {
            (knownLogSize, lastEventSequence) = try Self.recover(handle)
            try handle.seekToEnd()
        }
        try verify?(handle)
        if checkingCancellation { try Task.checkCancellation() }

        let envelope = EventEnvelope(
            eventSeq: lastEventSequence + 1,
            eventID: UUID(),
            eventType: draft.eventType,
            sessionID: draft.sessionID,
            processingRunID: draft.processingRunID,
            segmentationRunID: draft.segmentationRunID,
            segmentID: draft.segmentID,
            sourceStartFrame: draft.sourceStartFrame,
            sourceEndFrame: draft.sourceEndFrame,
            createdAt: draft.createdAt,
            payload: draft.payload
        )

        var line = try Self.encode(envelope)
        switch draft.eventType {
        case ClauseEventType.boundaryAssessed, ClauseEventType.boundaryPending,
             ClauseEventType.clauseClosed, ClauseEventType.priorityAssigned:
            try EventLogLine(index: Int(clamping: lastEventSequence), data: line).validateClausePayload()
        default:
            break
        }
        line.append(0x0A)

        try handle.write(contentsOf: line)
        try handle.synchronize()

        knownLogSize += UInt64(line.count)
        lastEventSequence = envelope.eventSeq
        return envelope
    }
}
