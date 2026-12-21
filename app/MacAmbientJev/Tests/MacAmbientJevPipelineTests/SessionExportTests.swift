import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import MacAmbientJevCore
@testable import MacAmbientJevPipeline

private let fixtureSampleRate = 16_000.0
/// Transcript frames per second: low enough that every fixture segment fits the shortest fixture audio.
private let transcriptSampleRate = 20.0

@Test
func savedTranscriptLoaderReportsNoTranscriptWithoutAGeneration() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession(withTranscript: false)

    let transcript = try SavedTranscriptLoader.load(sessionURL: fixture.sessionURL(session))

    #expect(transcript == .unavailable)
}

@Test
func savedTranscriptLoaderKeepsRawFillerTextForPresentationAndExport() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let raw = "えー、今日は公開鍵暗号を説明します。"
    let cleaned = "今日は公開鍵暗号を説明します。"
    let session = try await fixture.writeLiveSession(firstText: raw)
    let layout = SessionLayout(sessionURL: session.sessionURL)
    let asrEventsBefore = try asrEventLines(at: layout.eventsURL)

    let beforeResponse = try SavedTranscriptLoader.load(sessionURL: session.sessionURL)
    guard case .segments(_, let rawSegments) = beforeResponse else {
        Issue.record("expected saved transcript segments before boundary response")
        return
    }
    #expect(rawSegments.first?.text == raw)
    #expect(try LiveTranscriptProjection().rows(for: rawSegments).first?.text == raw)
    #expect(try TranscriptTextRenderer.render(rawSegments)
        == "[00:00] \(raw)\n[01:05] 今日の議題です\n")

    let assessedSession = try await fixture.saveFillerAssessment(session: session, rawText: raw)
    let afterResponse = try SavedTranscriptLoader.load(sessionURL: assessedSession.sessionURL)
    guard case .segments(_, let segments) = afterResponse else {
        Issue.record("expected saved transcript segments after boundary response")
        return
    }

    #expect(segments.first?.text == raw)
    let rows = try LiveTranscriptProjection().rows(for: segments)
    #expect(rows.first?.text == cleaned)
    let exportedText = "[00:00] \(cleaned)\n[01:05] 今日の議題です\n"
    #expect(try TranscriptTextRenderer.render(segments) == exportedText)

    let folder = try SessionExporter().export(session: assessedSession, to: fixture.resolvedExportRoot).folder
    #expect(try String(contentsOf: folder.appending(path: "transcript.txt"), encoding: .utf8) == exportedText)
    #expect(try asrEventLines(at: layout.eventsURL) == asrEventsBefore)
}

@Test
func savedTranscriptLoaderRejectsAnIncompleteEventTail() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let eventsURL = SessionLayout(sessionURL: session.sessionURL).eventsURL
    var bytes = try Data(contentsOf: eventsURL)
    bytes.append(contentsOf: "{\"schema_version\":4".utf8)
    try bytes.write(to: eventsURL)
    #expect(throws: EventLogTranscriptReaderError.self) {
        try SavedTranscriptLoader.load(sessionURL: session.sessionURL)
    }
}

@Test
func exporterWritesReadableTranscriptAndFlacAudio() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let samples: [Float] = (0..<32_000).map { sin(Float($0) * 0.05) * 0.5 }
    let session = try await fixture.writeLiveSession(samples: samples)

    let folder = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    #expect(folder.lastPathComponent == session.sessionURL.lastPathComponent)

    let transcript = try String(contentsOf: folder.appending(path: "transcript.txt"), encoding: .utf8)
    #expect(transcript == "[00:00] こんにちは\n[01:05] 今日の議題です\n")

    let exported = folder.appending(path: "audio.flac")
    let info = try TimelineAudioInfo(committedFrames: Int64(samples.count), gapEvents: [])
    let reader = try FLACTimelineReader(url: exported, info: info, sessionURL: folder)
    try reader.validateAudio()
    let decoded = try reader.readSamples(frameRange: 0..<Int64(samples.count))
    #expect(decoded.count == samples.count)
    for (index, sample) in samples.enumerated() {
        #expect(decoded[index] == Float(RecordingFLAC.quantize16(sample)!) / 32_768)
    }
    #expect(try Data(contentsOf: exported) == Data(contentsOf: SessionLayout(sessionURL: session.sessionURL).recordingFLACURL))
}

@Test
func exportRefusesARecordingThatIsNotYetFLAC() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession(compacted: false)

    #expect(throws: SessionExportError.recordingNotCompacted) {
        try SessionExporter().export(session: session, to: fixture.resolvedExportRoot)
    }
    if FileManager.default.fileExists(atPath: fixture.exportRoot.path) {
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.exportRoot.path).isEmpty)
    }
}

/// A 16 kHz mono 16-bit WAV of silence. Export copies the bytes, so only identity matters.
private func wavBytes(frames: Int) -> Data {
    func le32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) } }
    func le16(_ value: Int) -> [UInt8] { (0..<2).map { UInt8((value >> (8 * $0)) & 0xFF) } }
    let dataBytes = frames * 2
    var bytes: [UInt8] = Array("RIFF".utf8) + le32(36 + dataBytes) + Array("WAVEfmt ".utf8)
    bytes += le32(16) + le16(1) + le16(1) + le32(16_000) + le32(32_000) + le16(2) + le16(16)
    bytes += Array("data".utf8) + le32(dataBytes) + [UInt8](repeating: 0, count: dataBytes)
    return Data(bytes)
}

private func fileBytes(in directory: URL) throws -> [String: Data] {
    var result: [String: Data] = [:]
    for name in try FileManager.default.subpathsOfDirectory(atPath: directory.path).sorted() {
        let url = directory.appending(path: name)
        if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            result[name] = try Data(contentsOf: url)
        }
    }
    return result
}

private func asrEventLines(at eventsURL: URL) throws -> [Data] {
    let recovered = try SessionRecovery.recoverJSONL(Data(contentsOf: eventsURL))
    return try EventLogLine.decode(recovered.lines)
        .filter { $0.header.eventType == "asr.completed" }
        .map(\.data)
}

@Test
func exportKeepsTheSessionsInternalAudioUnchanged() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let layout = SessionLayout(sessionURL: session.sessionURL)
    let flacBefore = try Data(contentsOf: layout.recordingFLACURL)
    let storageBefore = try Data(contentsOf: layout.audioStorageURL)

    try SessionExporter().export(session: session, to: fixture.resolvedExportRoot)

    #expect(try Data(contentsOf: layout.recordingFLACURL) == flacBefore)
    #expect(try Data(contentsOf: layout.audioStorageURL) == storageBefore)
    #expect(!FileManager.default.fileExists(atPath: layout.processingDirectory.path))
}

@Test
func exportOfACorruptRecordingFailsAndKeepsThePriorExport() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let layout = SessionLayout(sessionURL: session.sessionURL)
    let prior = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    let priorBytes = try fileBytes(in: prior)

    let flac = try Data(contentsOf: layout.recordingFLACURL)
    try flac.prefix(flac.count / 2).write(to: layout.recordingFLACURL)

    #expect(throws: FLACTimelineReaderError.self) {
        try SessionExporter().export(session: session, to: fixture.resolvedExportRoot)
    }
    #expect(try fileBytes(in: prior) == priorBytes)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.exportRoot.path) == [prior.lastPathComponent])
}

@Test
func exportOfAnIncompleteGenerationFailsAndKeepsThePriorExport() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let layout = SessionLayout(sessionURL: session.sessionURL)
    let prior = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    let priorBytes = try fileBytes(in: prior)

    // A failed reprocess left one recognized segment and no further segments or completion events.
    let kept = ["pipeline.started", "processing.run.started", "segment.created", "asr.completed"]
    var seenSegment = false
    var seenRecognition = false
    let lines = try SessionRecovery.recoverJSONL(Data(contentsOf: layout.eventsURL)).lines
    var partial = Data()
    for (line, decoded) in zip(lines, try EventLogLine.decode(lines)) {
        let type = decoded.header.eventType
        guard kept.contains(type) else { continue }
        if type == "segment.created" { guard !seenSegment else { continue }; seenSegment = true }
        if type == "asr.completed" { guard !seenRecognition else { continue }; seenRecognition = true }
        partial.append(line)
        partial.append(0x0A)
    }
    try partial.write(to: layout.eventsURL)

    #expect(throws: ProcessingLogStateError.incompleteRecognition) {
        try SessionExporter().export(session: session, to: fixture.resolvedExportRoot)
    }
    #expect(try fileBytes(in: prior) == priorBytes)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.exportRoot.path) == [prior.lastPathComponent])
}

@Test
func exportUsesTheStoredFormEvenWhenTheCatalogRowPredatesCompaction() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession(compacted: false)
    guard case .recordedPCM = session.audioSource else {
        Issue.record("the catalog row was read while the recording was PCM")
        return
    }
    let layout = SessionLayout(sessionURL: session.sessionURL)
    _ = try RecordingAudioCompactor(interrupt: nil).compact(layout: layout)

    let folder = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder

    #expect(try Data(contentsOf: folder.appending(path: "audio.flac")) == Data(contentsOf: layout.recordingFLACURL))
}

@Test
func reexportReplacesTheSameFolder() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let first = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    #expect(first.lastPathComponent == session.sessionURL.lastPathComponent)
    try Data("stale".utf8).write(to: first.appending(path: "stale.txt"))
    try Data("edited".utf8).write(to: first.appending(path: "transcript.txt"))

    let second = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    #expect(second.lastPathComponent == session.sessionURL.lastPathComponent)

    #expect(second.standardizedFileURL == first.standardizedFileURL)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.exportRoot.path) == [first.lastPathComponent])
    #expect(try FileManager.default.contentsOfDirectory(atPath: second.path).sorted() == ["audio.flac", "transcript.txt"])
    #expect(try String(contentsOf: second.appending(path: "transcript.txt"), encoding: .utf8).hasPrefix("[00:00] こんにちは"))
}

@Test
func exporterCopiesImportedOriginalByteForByte() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let original = wavBytes(frames: 1_600)
    let session = try await fixture.writeImportedSession(
        originalFilename: "定例会議.wav", originalBytes: original
    )

    let folder = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder

    #expect(folder.lastPathComponent == session.sessionURL.lastPathComponent)
    #expect(try Data(contentsOf: folder.appending(path: "audio.wav")) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["audio.wav", "transcript.txt"])
    let layout = SessionLayout(sessionURL: session.sessionURL)
    #expect(try Data(contentsOf: layout.audioDirectory.appending(path: "original.wav")) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: layout.audioDirectory.path).sorted()
        == ["original.wav", "storage.json"])
    #expect(try String(contentsOf: folder.appending(path: "transcript.txt"), encoding: .utf8)
        == "[00:00] こんにちは\n[01:05] 今日の議題です\n")
}
 
@Test
func maximumLengthSessionFolderExportsWithFixedStagingName() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let original = wavBytes(frames: 1_600)
    let session = try await fixture.writeImportedSession(
        originalFilename: String(repeating: "a", count: 300) + ".wav",
        originalBytes: original
    )

    let folder = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder

    #expect(folder.lastPathComponent == session.sessionURL.lastPathComponent)
    #expect(folder.lastPathComponent.utf8.count == 255)
    #expect(try Data(contentsOf: folder.appending(path: "audio.wav")) == original)
    #expect(try String(contentsOf: folder.appending(path: "transcript.txt"), encoding: .utf8)
        == "[00:00] こんにちは\n[01:05] 今日の議題です\n")
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.exportRoot.path)
        == [folder.lastPathComponent])
}

@Test
func exporterRefusesSessionWithoutTranscriptAndWritesNothing() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession(withTranscript: false)

    #expect(throws: SessionExportError.noTranscript) {
        try SessionExporter().export(session: session, to: fixture.resolvedExportRoot)
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.exportRoot.path))
}

struct ExportFixture {
    let root: URL
    let sessionsRoot: URL
    var exportRoot: URL { root.appending(path: "exports", directoryHint: .isDirectory) }
    var resolvedExportRoot: ResolvedExportDestination { get throws { try ExportDestinationPath.resolve(exportRoot.path) } }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        sessionsRoot = root.appending(path: "sessions", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sessionsRoot, withIntermediateDirectories: true)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    func sessionURL(_ session: SavedSession) -> URL {
        session.sessionURL
    }

    func writeLiveSession(
        samples: [Float] = (0..<32_000).map { sin(Float($0) * 0.05) * 0.5 },
        withTranscript: Bool = true,
        compacted: Bool = true,
        firstText: String = "こんにちは"
    ) async throws -> SavedSession {
        let id = UUID()
        let session = try writeManifest(id: id, source: .recording(.microphone))
        let layout = SessionLayout(sessionURL: session)
        let writer = try DurableAudioWriter(directory: layout.processingDirectory, chunkDurationSeconds: (fixtureSampleRate * 0.5) / CanonicalAudio.sampleRate, sessionURL: layout.sessionURL)
        try await writer.append(samples: samples)
        let checkpoint = try await writer.finish()
        if compacted {
            let pcm = try ProcessingTimelineReader(directory: layout.processingDirectory, checkpoint: checkpoint, sessionURL: layout.sessionURL)
            try RecordingFLAC.write(reader: pcm, to: layout.recordingFLACURL, sessionURL: layout.sessionURL)
            try SessionAudioStorageStore(layout: layout).save(.recordingFLAC(pcm.info))
            try FileManager.default.removeItem(at: layout.processingDirectory)
        }
        if withTranscript { try await writeTranscript(sessionID: id, session: session, audioFrames: Int64(samples.count), firstText: firstText) }
        return try readable(id)
    }

    func writeImportedSession(
        originalFilename: String,
        originalBytes: Data
    ) async throws -> SavedSession {
        let id = UUID()
        let session = try writeManifest(id: id, source: .imported(originalFilename: originalFilename))
        let audio = session.appending(path: "audio", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let ext = URL(fileURLWithPath: originalFilename).pathExtension
        try originalBytes.write(to: audio.appending(path: "original.\(ext)"))
        try SessionAudioStorageStore(layout: SessionLayout(sessionURL: session))
            .save(.importedOriginal(TimelineAudioInfo(committedFrames: 1_600, gapEvents: [])))
        try await writeTranscript(sessionID: id, session: session, audioFrames: 1_600)
        return try readable(id)
    }

    func summary(_ id: UUID) throws -> SavedSessionSummary {
        try #require(SavedSessionCatalog(fileManager: .default).list(sessionsRoot: sessionsRoot).first { $0.sessionID == id })
    }

    private func readable(_ id: UUID) throws -> SavedSession {
        guard case .readable(let session) = try summary(id) else {
            throw ExportFixtureError.unreadable(id)
        }
        return session
    }

    private func writeManifest(
        id: UUID,
        source: SessionSource
    ) throws -> URL {
        let paths = AppPaths(applicationSupportURL: root, cacheURL: root, sessionsRootOverride: sessionsRoot)
        return try SessionBootstrapper(fileManager: .default).createSession(
            paths: paths, sessionID: id, source: source,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000), timeZone: TimeZone(secondsFromGMT: 0)!
        )
    }

    private func writeTranscript(
        sessionID: UUID,
        session: URL,
        audioFrames: Int64,
        firstText: String = "こんにちは"
    ) async throws {
        let writer = try SessionWriter(sessionURL: session)
        let texts = [firstText, "今日の議題です", "  "]
        let segments = [
            SegmentReference(segmentationRunID: "seg-run", segmentID: "seg-1", speechRanges: [0..<20]),
            SegmentReference(segmentationRunID: "seg-run", segmentID: "seg-2", speechRanges: [(65 * 20)..<(67 * 20)]),
            SegmentReference(segmentationRunID: "seg-run", segmentID: "seg-3", speechRanges: [(70 * 20)..<(71 * 20)]),
        ]
        let provenance = RunProvenance(engine: "test", model: "test", version: "test", configuration: [:])
        let generation = PipelineGeneration(
            id: UUID(), runs: ActiveRuns(segmentation: "seg-run", asr: "asr-run"), sampleRate: transcriptSampleRate,
            segmentationProvenance: provenance, asrProvenance: provenance
        )
        try await writer.append(generation.startEvent(sessionID: sessionID))
        for (stage, runID) in [(ProcessingStage.segmentation, "seg-run"), (.asr, "asr-run")] {
            try await writer.append(EventDraft(
                eventType: "processing.run.started", sessionID: sessionID, processingRunID: runID,
                payload: ProcessingRunStartedPayload(stage: stage, provenance: provenance)
            ))
        }
        for segment in segments {
            try await writer.append(EventDraft.segmentCreated(sessionID: sessionID, segment: segment))
        }
        let frameCount = audioFrames
        try await writer.append(EventDraft(
            eventType: "segmentation.input.sealed", sessionID: sessionID, segmentationRunID: "seg-run",
            payload: SegmentationInputSealedPayload(frameCount: frameCount)
        ))
        try await writer.append(EventDraft(
            eventType: "segmentation.completed", sessionID: sessionID, segmentationRunID: "seg-run",
            payload: SegmentationCompletedPayload(consumedFrames: frameCount, segmentCount: segments.count)
        ))
        try await writer.append(EventDraft(
            eventType: "processing.run.completed", sessionID: sessionID, processingRunID: "seg-run",
            payload: ProcessingRunCompletedPayload(
                stage: .segmentation, succeeded: true, completedCount: segments.count, failedCount: 0
            )
        ))
        for (segment, text) in zip(segments, texts) {
            try await writer.append(EventDraft(
                eventType: "asr.completed", sessionID: sessionID, processingRunID: "asr-run",
                segmentationRunID: "seg-run", segmentID: segment.segmentID,
                sourceStartFrame: segment.startFrame, sourceEndFrame: segment.endFrame,
                payload: ASRCompletedEventPayload(text: text, detectedLanguage: "ja", provenance: provenance)
            ))
        }
        try await writer.append(EventDraft(
            eventType: "processing.run.completed", sessionID: sessionID, processingRunID: "asr-run",
            payload: ProcessingRunCompletedPayload(
                stage: .asr, succeeded: true, completedCount: segments.count, failedCount: 0
            )
        ))
        try ProcessingMetadataStore(sessionURL: session).save(
            ProcessingMetadata(generationID: generation.id, state: .complete, failureReason: nil)
        )
    }

    func saveFillerAssessment(session: SavedSession, rawText: String) async throws -> SavedSession {
        let layout = SessionLayout(sessionURL: session.sessionURL)
        let recovered = try SessionRecovery.recoverJSONL(Data(contentsOf: layout.eventsURL))
        let recognized = try EventLogLine.decode(recovered.lines)
            .filter { $0.header.eventType == "asr.completed" }
            .map { line -> (source: SegmentTextReference, text: String) in
                let body = try line.body(ASRCompletedBody.self)
                return (
                    try SegmentTextReference(
                        segmentationRunID: "seg-run", segmentID: body.segmentID,
                        asrRunID: "asr-run", asrEventSeq: line.header.eventSeq
                    ),
                    body.text
                )
            }
            .filter { ASRRecognitionOutcome(text: $0.text) == .recognized }
        guard recognized.count == 2, recognized[0].text == rawText else {
            throw EventLogTranscriptReaderError.inconsistentClauseRun(
                runID: "asr-run", reason: "fixture ASR sources do not match the boundary assessment"
            )
        }

        let boundaryRunID = "boundary-run"
        let priorityRunID = "priority-run"
        let identity = try DecisionModelIdentity(backend: "test-backend", model: "fixture", modelRevision: String(repeating: "a", count: 64))
        let writer = try SessionWriter(sessionURL: session.sessionURL)
        try await writer.append(EventDraft(
            eventType: "processing.run.started",
            sessionID: session.sessionID,
            processingRunID: boundaryRunID,
            payload: ProcessingRunStartedPayload(
                stage: .clauseBoundary,
                provenance: DecisionRunProvenance.boundary(identity: identity)
            )
        ))

        var assembly = ClauseBoundaryAssembly(boundaryRunID: boundaryRunID)
        var clauses: [ClauseUnit] = []
        for index in recognized.indices {
            let input = recognized[index]
            let candidates = try ClauseBoundaryCandidate.candidates(in: input.text)
            let next: NextSegmentHead?
            let continuationProbability: Double?
            if index + 1 < recognized.count {
                let successor = recognized[index + 1]
                next = try NextSegmentHead(
                    source: successor.source,
                    text: String(successor.text.prefix(ClauseBoundaryPolicy.nextHeadCharacterLimit))
                )
                continuationProbability = 0.1
            } else {
                next = nil
                continuationProbability = nil
            }
            let assessment = try ClauseBoundaryAssessment(
                source: input.source,
                candidates: candidates,
                probabilities: Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, 0.1) }),
                nextHead: next,
                continuationProbability: continuationProbability,
                fillerRanges: index == 0 ? [try TextUTF16Range(start: 0, end: 2)] : [],
                request: try DecisionRequestRecord(requestID: "boundary-request-\(index + 1)", inputTokens: 1),
                sourceDecision: .assessed
            )
            try await writer.append(EventDraft(
                eventType: ClauseEventType.boundaryAssessed,
                sessionID: session.sessionID,
                processingRunID: boundaryRunID,
                payload: assessment
            ))
            let delta = try assembly.consume(ClauseAssemblyInput(
                source: input.source, text: input.text, state: .assessed(assessment)
            ))
            for clause in delta.closed {
                try await writer.append(EventDraft(
                    eventType: ClauseEventType.clauseClosed,
                    sessionID: session.sessionID,
                    processingRunID: boundaryRunID,
                    payload: clause
                ))
                clauses.append(clause)
            }
        }
        for clause in try assembly.finish().closed {
            try await writer.append(EventDraft(
                eventType: ClauseEventType.clauseClosed,
                sessionID: session.sessionID,
                processingRunID: boundaryRunID,
                payload: clause
            ))
            clauses.append(clause)
        }
        guard clauses.count == recognized.count else {
            throw EventLogTranscriptReaderError.inconsistentClauseRun(
                runID: boundaryRunID, reason: "fixture boundary run did not close every recognized source"
            )
        }
        try await writer.append(EventDraft(
            eventType: "processing.run.completed",
            sessionID: session.sessionID,
            processingRunID: boundaryRunID,
            payload: ProcessingRunCompletedPayload(
                stage: .clauseBoundary, succeeded: true, completedCount: recognized.count, failedCount: 0
            )
        ))

        try await writer.append(EventDraft(
            eventType: "processing.run.started",
            sessionID: session.sessionID,
            processingRunID: priorityRunID,
            payload: ProcessingRunStartedPayload(
                stage: .contentPriority,
                provenance: DecisionRunProvenance.priority(identity: identity)
            )
        ))
        let priorityRequestID = "priority-request"
        let assignments = try clauses.enumerated().map { index, clause in
            let decision = try ContentPriorityDecision(
                priority: .primary, confidence: 1.0,
                probabilities: ["PRIMARY": 1.0, "LOW_PRIORITY": 0.0]
            )
            return try ClausePriorityAssignment(
                reference: clause.reference,
                priority: .primary,
                needsRetry: false,
                decision: .classified(
                    requestID: priorityRequestID,
                    answerKey: String(format: "u%04d", index + 1),
                    response: decision
                )
            )
        }
        try await writer.append(EventDraft(
            eventType: ClauseEventType.priorityAssigned,
            sessionID: session.sessionID,
            processingRunID: priorityRunID,
            payload: try ContentPriorityAssignedPayload(
                assignments: assignments,
                request: try DecisionRequestRecord(requestID: priorityRequestID, inputTokens: 1)
            )
        ))
        try await writer.append(EventDraft(
            eventType: "processing.run.completed",
            sessionID: session.sessionID,
            processingRunID: priorityRunID,
            payload: ProcessingRunCompletedPayload(
                stage: .contentPriority, succeeded: true, completedCount: assignments.count, failedCount: 0
            )
        ))

        let generationID = try #require(try EventLogTranscriptReader().read(
            eventsURL: layout.eventsURL, sessionID: session.sessionID
        )).state.generation.id
        try await writer.append(DecisionRunReplacement(
            generationID: generationID, previous: nil,
            replacement: DecisionRunIDs(boundary: boundaryRunID, priority: priorityRunID)
        ).selectionEvent(sessionID: session.sessionID))
        return try readable(session.sessionID)
    }
}

private enum ExportFixtureError: Error {
    case unreadable(UUID)
}

/// A row whose whole text is one clause with `priority`, or an unsplit row when nil.
private func segment(
    _ id: String,
    startMilliseconds: Int64,
    text: String,
    fillerRanges: [TextUTF16Range],
    priority: ContentPriority? = nil
) throws -> MaterializedTranscriptSegment {
    let end = startMilliseconds + 1_000
    var slices: [ClauseRowSlice] = []
    if let priority {
        slices = [ClauseRowSlice(
            reference: try ClauseReference(boundaryRunID: "boundary", clauseID: "c1_0"),
            sourceRange: try TextUTF16Range(start: 0, end: text.utf16.count),
            priority: priority, needsRetry: false
        )]
    }
    return try MaterializedTranscriptSegment.fixture(
        segmentID: id,
        startMilliseconds: startMilliseconds,
        endMilliseconds: end,
        text: text,
        fillerRanges: fillerRanges,
        clauseState: priority == nil ? nil : .classified,
        clauseSlices: slices
    )
}

@Test
func transcriptTextHasExactlyTheRowsTheScreenShows() throws {
    let segments = [
        try segment("kept", startMilliseconds: 0, text: "残る発話", fillerRanges: []),
        try segment("empty", startMilliseconds: 1_000, text: " \n", fillerRanges: []),
        try segment("conversation", startMilliseconds: 2_000, text: "別の会話", fillerRanges: []),
        try segment(
            "low", startMilliseconds: 3_000, text: "えーと、低優先度本文",
            fillerRanges: [try TextUTF16Range(start: 0, end: 3)], priority: .lowPriority
        ),
        try segment(
            "filler-only", startMilliseconds: 4_000, text: "えー、",
            fillerRanges: [try TextUTF16Range(start: 0, end: 2)]
        ),
    ]

    let rows = try LiveTranscriptProjection().rows(for: segments)
    let lines = try TranscriptTextRenderer.render(segments).split(separator: "\n", omittingEmptySubsequences: false)

    #expect(rows.map(\.segmentID) == ["kept", "conversation"])
    #expect(rows.map(\.text) == ["残る発話", "別の会話"])
    #expect(lines == ["[00:00] 残る発話", "[00:02] 別の会話", ""])
}

@Test
func mixedClausePrioritiesExportOnlyTheNonLowText() throws {
    let raw = "えー、重要。余談。"
    let ranges = [try TextUTF16Range(start: 0, end: 6), try TextUTF16Range(start: 6, end: raw.utf16.count)]
    let slices = try ranges.enumerated().map { index, range in
        ClauseRowSlice(
            reference: try ClauseReference(boundaryRunID: "boundary", clauseID: "c1_\(range.start)"),
            sourceRange: range,
            priority: index == 0 ? .primary : .lowPriority, needsRetry: false
        )
    }
    let mixed = try MaterializedTranscriptSegment.fixture(
        segmentID: "mixed", startMilliseconds: 0, endMilliseconds: 1_000,
        text: raw,
        fillerRanges: [try TextUTF16Range(start: 0, end: 2)],
        clauseState: .classified, clauseSlices: slices
    )
    let row = try #require(LiveTranscriptProjection().rows(for: [mixed]).first)
    #expect(mixed.text == raw)
    #expect(row.text == "重要。")
    #expect(try TranscriptTextRenderer.render([mixed]) == "[00:00] 重要。\n")
}

@Test
func transcriptTextWritesTwoTimestampedRows() throws {
    let segments = [
        try segment("first", startMilliseconds: 7_000, text: "本文", fillerRanges: []),
        try segment("second", startMilliseconds: 62_000, text: "次", fillerRanges: []),
    ]

    #expect(try TranscriptTextRenderer.render(segments) == "[00:07] 本文\n[01:02] 次\n")
}

@Test
func transcriptTextReplacesLineBreaksSoEachUtteranceIsOneLine() throws {
    let text = "一行目\r\n二行目\n三行目\r四行目\u{2028}五行目\u{2029}六行目"
    let rendered = try TranscriptTextRenderer.render([
        try segment("multi", startMilliseconds: 0, text: text, fillerRanges: [])
    ])

    #expect(rendered == "[00:00] 一行目 二行目 三行目 四行目 五行目 六行目\n")
}

@Test
func corruptProcessingMetadataBlocksExportButKeepsTheSessionReprocessable() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let written = try await fixture.writeLiveSession()
    try Data("{broken".utf8).write(to: fixture.sessionURL(written).appending(path: "processing_metadata.json"))

    let summary = try fixture.summary(written.sessionID)
    guard case .readable(let session) = summary else {
        Issue.record("expected a readable session, got \(summary)")
        return
    }

    #expect(summary.canReprocess)
    guard case .corrupted(let reason) = session.processingStatus else {
        Issue.record("expected corrupted derived results, got \(session.processingStatus)")
        return
    }
    #expect(throws: SessionExportError.transcriptCorrupted(reason)) {
        try SessionExporter().export(session: session, to: fixture.resolvedExportRoot)
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.exportRoot.path))
}

private struct InjectedFailure: Error, LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

private func hiddenName(_ session: SavedSession, _ suffix: String) -> String {
    ".export-\(session.sessionID.uuidString.lowercased()).\(suffix)"
}

private func windowsRenameError(for destination: URL, code: Int) -> CocoaError {
    CocoaError(.fileReadUnknown, userInfo: [
        NSFilePathErrorKey: destination.path,
        NSUnderlyingErrorKey: NSError(domain: "NSWin32ErrorDomain", code: code),
        NSLocalizedDescriptionKey: "セッションファイルへのアクセスに失敗しました (Windows \(code)): \(destination.path)",
    ])
}

private func windowsAccessDeniedError(for destination: URL) -> CocoaError {
    windowsRenameError(for: destination, code: 5)
}

/// Real directory operations, except where `failing` names a failure to inject.
private func operations(
    failRemove: (@Sendable (URL) -> String?)? = nil,
    failRename: (@Sendable (URL, URL) -> String?)? = nil,
    throwRename: (@Sendable (URL, URL) -> (any Error)?)? = nil
) -> SessionExporter.DirectoryOperations {
    SessionExporter.DirectoryOperations(
        remove: { url, root in
            if let reason = failRemove?(url) { throw InjectedFailure(reason: reason) }
            try SessionExporter.DirectoryOperations.live.remove(url, root)
        },
        rename: { source, destination, root in
            if let error = throwRename?(source, destination) { throw error }
            if let reason = failRename?(source, destination) { throw InjectedFailure(reason: reason) }
            try SessionExporter.DirectoryOperations.live.rename(source, destination, root)
        }
    )
}

@Test
func windowsAccessDeniedDuringFreshPublicationExplainsFolderProtectionAndRemovesStaging() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let resolvedRoot = try ExportDestinationPath.resolve(fixture.exportRoot.path).url
    let destination = resolvedRoot.appending(path: session.sessionURL.lastPathComponent, directoryHint: .isDirectory)
    let staging = resolvedRoot.appending(path: hiddenName(session, "partial"), directoryHint: .isDirectory)
    let originalError = windowsAccessDeniedError(for: destination).localizedDescription
    let expected = SessionExportError.windowsStagingPublicationAccessDenied(
        staging: staging.path, destination: destination.path, originalError: originalError
    )
    let exporter = SessionExporter(operations: operations(throwRename: { source, _ in
        source.lastPathComponent.hasSuffix(".partial") ? windowsAccessDeniedError(for: destination) : nil
    }))

    #expect(throws: expected) {
        try exporter.export(session: session, to: fixture.resolvedExportRoot)
    }

    #expect(!FileManager.default.fileExists(atPath: staging.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.exportRoot.path).isEmpty)
}

@Test
func windowsAccessDeniedDuringReplacementExplainsFolderProtectionAndRestoresPreviousBundle() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let prior = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    let priorBytes = try fileBytes(in: prior)
    let destination = prior
    let staging = prior.deletingLastPathComponent().appending(path: hiddenName(session, "partial"), directoryHint: .isDirectory)
    let originalError = windowsAccessDeniedError(for: destination).localizedDescription
    let expected = SessionExportError.windowsStagingPublicationAccessDenied(
        staging: staging.path, destination: destination.path, originalError: originalError
    )
    let exporter = SessionExporter(operations: operations(throwRename: { source, _ in
        source.lastPathComponent.hasSuffix(".partial") ? windowsAccessDeniedError(for: destination) : nil
    }))

    #expect(throws: expected) {
        try exporter.export(session: session, to: fixture.resolvedExportRoot)
    }

    #expect(try fileBytes(in: prior) == priorBytes)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.exportRoot.path) == [prior.lastPathComponent])
}

@Test(arguments: [112, 39])
func win32DiskFullDuringPublicationReportsExportDiskSpaceAndRemovesStaging(code: Int) async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let destination = fixture.exportRoot.appending(path: session.sessionURL.lastPathComponent, directoryHint: .isDirectory)
    let staging = fixture.exportRoot.appending(path: hiddenName(session, "partial"), directoryHint: .isDirectory)
    let osError = windowsRenameError(for: staging.appending(path: "audio.flac"), code: code).localizedDescription
    let exporter = SessionExporter(operations: operations(throwRename: { source, _ in
        source.lastPathComponent.hasSuffix(".partial")
            ? windowsRenameError(for: staging.appending(path: "audio.flac"), code: code) : nil
    }))

    #expect(throws: SessionExportError.outOfSpace(osError: osError)) {
        try exporter.export(session: session, to: fixture.resolvedExportRoot)
    }

    #expect(SessionExportError.outOfSpace(osError: osError).localizedDescription
        == "書き出し先の空き容量が不足しています。ディスクの空き容量を増やすか、別の書き出し先を選んでください")
    #expect(!FileManager.default.fileExists(atPath: staging.path))
    #expect(!FileManager.default.fileExists(atPath: destination.path))
}

@Test(arguments: [112, 39])
func win32DiskFullBeforeTheStagingFolderExistsReportsExportDiskSpace(code: Int) async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    try FileManager.default.createDirectory(
        at: fixture.exportRoot.appending(path: hiddenName(session, "previous"), directoryHint: .isDirectory),
        withIntermediateDirectories: true
    )
    let failure = windowsRenameError(for: fixture.exportRoot, code: code)
    let exporter = SessionExporter(operations: operations(throwRename: { _, _ in failure }))

    #expect(throws: SessionExportError.outOfSpace(osError: failure.localizedDescription)) {
        try exporter.export(session: session, to: fixture.resolvedExportRoot)
    }
}

@Test
func posixNoSpaceDuringReplacementReportsExportDiskSpaceAndKeepsPreviousBundle() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let prior = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    let priorBytes = try fileBytes(in: prior)
    let noSpace = CocoaError(.fileWriteOutOfSpace)
    let exporter = SessionExporter(operations: operations(throwRename: { source, _ in
        source.lastPathComponent.hasSuffix(".partial") ? noSpace : nil
    }))

    #expect(throws: SessionExportError.outOfSpace(osError: noSpace.localizedDescription)) {
        try exporter.export(session: session, to: fixture.resolvedExportRoot)
    }

    #expect(try fileBytes(in: prior) == priorBytes)
}

@Test
func windowsAccessDeniedMovingExistingExportAsideExplainsOpenFilesFirst() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let prior = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    let priorBytes = try fileBytes(in: prior)
    let previous = prior.deletingLastPathComponent().appending(path: hiddenName(session, "previous"), directoryHint: .isDirectory)
    let originalError = windowsAccessDeniedError(for: previous).localizedDescription
    let expected = SessionExportError.windowsPreviousExportMoveAccessDenied(
        existingExport: prior.path, previous: previous.path, originalError: originalError
    )
    let exporter = SessionExporter(operations: operations(throwRename: { source, _ in
        source.lastPathComponent == prior.lastPathComponent ? windowsAccessDeniedError(for: previous) : nil
    }))

    #expect(throws: expected) {
        try exporter.export(session: session, to: fixture.resolvedExportRoot)
    }

    #expect(try fileBytes(in: prior) == priorBytes)
    #expect(!FileManager.default.fileExists(atPath: previous.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.exportRoot.path) == [prior.lastPathComponent])
}

@Test
func windowsSharingViolationDuringPublicationPassesThroughUnchanged() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let destination = fixture.exportRoot.appending(path: session.sessionURL.lastPathComponent, directoryHint: .isDirectory)
    let staging = fixture.exportRoot.appending(path: hiddenName(session, "partial"), directoryHint: .isDirectory)
    let originalError = windowsRenameError(for: destination, code: 32)
    let exporter = SessionExporter(operations: operations(throwRename: { source, _ in
        source.lastPathComponent.hasSuffix(".partial") ? originalError : nil
    }))

    let thrown = try #require(throws: CocoaError.self) {
        try exporter.export(session: session, to: fixture.resolvedExportRoot)
    }

    #expect((thrown as NSError).isEqual(originalError as NSError))
    #expect(!FileManager.default.fileExists(atPath: staging.path))
}

@Test
func windowsAccessDeniedDuringRecoveryPassesThroughUnchanged() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let destination = fixture.exportRoot.appending(path: session.sessionURL.lastPathComponent, directoryHint: .isDirectory)
    let previous = fixture.exportRoot.appending(path: hiddenName(session, "previous"), directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
    let originalError = windowsAccessDeniedError(for: destination)
    let exporter = SessionExporter(operations: operations(throwRename: { source, _ in
        source.lastPathComponent == previous.lastPathComponent ? originalError : nil
    }))

    let thrown = try #require(throws: CocoaError.self) {
        try exporter.export(session: session, to: fixture.resolvedExportRoot)
    }

    #expect((thrown as NSError).isEqual(originalError as NSError))
    #expect(FileManager.default.fileExists(atPath: previous.path))
    #expect(!FileManager.default.fileExists(atPath: destination.path))
}

@Test
func failedPublicationRestoresThePreviousBundle() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let prior = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    let priorBytes = try fileBytes(in: prior)

    let exporter = SessionExporter(operations: operations(failRename: { source, _ in
        source.lastPathComponent.hasSuffix(".partial") ? "publish refused" : nil
    }))
    #expect(throws: InjectedFailure.self) {
        try exporter.export(session: session, to: fixture.resolvedExportRoot)
    }

    #expect(try fileBytes(in: prior) == priorBytes)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.exportRoot.path) == [prior.lastPathComponent])
}

@Test
func unrestorablePreviousBundleIsReportedWhereItWasLeft() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let prior = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    let priorBytes = try fileBytes(in: prior)

    let exporter = SessionExporter(operations: operations(failRename: { source, destination in
        if source.lastPathComponent.hasSuffix(".partial") { return "publish refused" }
        if destination.lastPathComponent == prior.lastPathComponent { return "restore refused" }
        return nil
    }))
    let previous = prior.deletingLastPathComponent().appending(path: hiddenName(session, "previous"), directoryHint: .isDirectory)
    #expect(throws: SessionExportError.previousExportNotRestored(
        path: previous.path, exportFailure: "publish refused", restoreFailure: "restore refused"
    )) {
        try exporter.export(session: session, to: fixture.resolvedExportRoot)
    }

    #expect(try fileBytes(in: previous) == priorBytes)
    #expect(!FileManager.default.fileExists(atPath: prior.path))
}

@Test
func failedPublicationReportsBothTheFailureAndTheStagingCleanupFailure() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let stagingRoot = try ExportDestinationPath.resolve(fixture.exportRoot.path).url
    let staging = stagingRoot.appending(path: hiddenName(session, "partial"), directoryHint: .isDirectory)

    let exporter = SessionExporter(operations: operations(
        failRemove: { $0.lastPathComponent.hasSuffix(".partial") ? "cleanup refused" : nil },
        failRename: { source, _ in source.lastPathComponent.hasSuffix(".partial") ? "publish refused" : nil }
    ))
    let message = SessionExportError.stagingNotRemoved(
        path: staging.path, exportFailure: "publish refused", cleanupFailure: "cleanup refused"
    )
    #expect(throws: message) {
        try exporter.export(session: session, to: fixture.resolvedExportRoot)
    }
}

@Test
func publishedReplacementReturnsWarningWhenPreviousBundleCannotBeRemoved() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let prior = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    try Data("edited".utf8).write(to: prior.appending(path: "transcript.txt"))
    let previous = prior.deletingLastPathComponent().appending(path: hiddenName(session, "previous"), directoryHint: .isDirectory)

    let exporter = SessionExporter(operations: operations(failRemove: { url in
        url.lastPathComponent.hasSuffix(".previous") ? "cleanup refused" : nil
    }))
    let published = try exporter.export(session: session, to: fixture.resolvedExportRoot)
    #expect(published.folder == prior)
    #expect(published.warning == .previousExportNotRemoved(path: previous.path, cleanupFailure: "cleanup refused"))

    #expect(try String(contentsOf: prior.appending(path: "transcript.txt"), encoding: .utf8)
        .hasPrefix("[00:00] こんにちは"))
    #expect(try String(contentsOf: previous.appending(path: "transcript.txt"), encoding: .utf8) == "edited")
}

@Test
func exportFailsWithoutTouchingAnythingWhenTheFolderNameIsTakenByAFile() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let taken = fixture.exportRoot.appending(path: session.sessionURL.lastPathComponent)
    try FileManager.default.createDirectory(at: fixture.exportRoot, withIntermediateDirectories: true)
    try Data("not a bundle".utf8).write(to: taken)

    #expect(throws: (any Error).self) {
        try SessionExporter().export(session: session, to: fixture.resolvedExportRoot)
    }

    #expect(try Data(contentsOf: taken) == Data("not a bundle".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.exportRoot.path) == [taken.lastPathComponent])
}

@Test
func exportRestoresABundleLeftAsideByAnInterruptedReplacement() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let aside = fixture.exportRoot.appending(path: hiddenName(session, "previous"), directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
    try Data("older".utf8).write(to: aside.appending(path: "transcript.txt"))

    let folder = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder

    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.exportRoot.path) == [folder.lastPathComponent])
    #expect(try String(contentsOf: folder.appending(path: "transcript.txt"), encoding: .utf8)
        .hasPrefix("[00:00] こんにちは"))
}

@Test
func exportDropsAStaleAsideBundleWhenTheDestinationExists() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let prior = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    let aside = fixture.exportRoot.appending(path: hiddenName(session, "previous"), directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
    try Data("older".utf8).write(to: aside.appending(path: "transcript.txt"))

    try SessionExporter().export(session: session, to: fixture.resolvedExportRoot)

    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.exportRoot.path) == [prior.lastPathComponent])
}

@Test
func exportClearsStagingLeftByAnInterruptedExportOfAnotherSession() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let root = fixture.exportRoot
    let fileManager = FileManager.default
    try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
    let otherStaging = root.appending(path: ".export-\(UUID().uuidString.lowercased()).partial", directoryHint: .isDirectory)
    try fileManager.createDirectory(at: otherStaging, withIntermediateDirectories: true)
    try Data("half".utf8).write(to: otherStaging.appending(path: "transcript.txt"))
    let keep = [
        ".export-\(UUID().uuidString).partial",
        ".export-not-a-uuid.partial",
        ".export-\(UUID().uuidString.lowercased()).partial.bak",
        ".hidden-notes",
        "user-folder",
    ]
    for name in keep { try fileManager.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true) }

    let result = try SessionExporter().export(session: session, to: ExportDestinationPath.resolve(root.path))

    #expect(result.warning == nil)
    #expect(!fileManager.fileExists(atPath: otherStaging.path))
    let remaining = Set(try fileManager.contentsOfDirectory(atPath: root.path))
    #expect(remaining == Set(keep + [session.sessionURL.lastPathComponent]))
}

@Test(.timeLimit(.minutes(10)))
func cancelledExportLeavesOnlyStagingAndTheNextExportClearsIt() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let prior = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    let priorTranscript = "published version"
    try Data(priorTranscript.utf8).write(to: prior.appending(path: "transcript.txt"))
    let priorBytes = try fileBytes(in: prior)
    let abandonedName = ".export-\(UUID().uuidString.lowercased()).partial"
    try FileManager.default.createDirectory(at: fixture.exportRoot.appending(path: abandonedName), withIntermediateDirectories: true)
    let exporter = SessionExporter(operations: .init(
        remove: { url, root in
            try SessionExporter.DirectoryOperations.live.remove(url, root)
            if url.lastPathComponent == abandonedName { withUnsafeCurrentTask { $0?.cancel() } }
        },
        rename: { try SessionExporter.DirectoryOperations.live.rename($0, $1, $2) }
    ))
    let task = Task.detached { try exporter.export(session: session, to: fixture.resolvedExportRoot) }
    do { _ = try await task.value; Issue.record("expected cancellation") }
    catch is CancellationError {} catch { Issue.record("unexpected error: \(error)") }
    let staging = fixture.exportRoot.appending(path: hiddenName(session, "partial"))
    #expect(try fileBytes(in: prior) == priorBytes)
    #expect(try String(contentsOf: prior.appending(path: "transcript.txt"), encoding: .utf8) == priorTranscript)
    #expect(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.exportRoot.path))
        == Set([prior.lastPathComponent, staging.lastPathComponent]))
    let published = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    #expect(!FileManager.default.fileExists(atPath: staging.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.exportRoot.path) == [prior.lastPathComponent])
    #expect(try String(contentsOf: published.appending(path: "transcript.txt"), encoding: .utf8)
        == "[00:00] こんにちは\n[01:05] 今日の議題です\n")
}

@Test
func staleStagingThatCannotBeRemovedIsReportedAsAWarning() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let root = fixture.exportRoot
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let name = ".export-\(UUID().uuidString.lowercased()).partial"
    try FileManager.default.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true)

    let exporter = SessionExporter(operations: operations(failRemove: { url in
        url.lastPathComponent == name ? "cleanup refused" : nil
    }))
    let result = try exporter.export(session: session, to: ExportDestinationPath.resolve(root.path))

    let stalePath = result.folder.deletingLastPathComponent().appending(path: name).path
    #expect(result.warning == .staleStagingNotRemoved(path: stalePath, cleanupFailure: "cleanup refused"))
    #expect(FileManager.default.fileExists(atPath: result.folder.appending(path: "transcript.txt").path))
}

@Test
func existingExportIgnoresASymlinkedTranscriptAndADirectoryNamedLikeTheAudio() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let folder = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    let transcript = folder.appending(path: "transcript.txt")
    let audio = folder.appending(path: "audio.flac")
    let outside = fixture.root.appending(path: "outside.txt")
    let outsideAudio = fixture.root.appending(path: "outside.flac")
    try FileManager.default.moveItem(at: transcript, to: outside)
    try FileManager.default.moveItem(at: audio, to: outsideAudio)

    try FileManager.default.createSymbolicLink(at: transcript, withDestinationURL: outside)
    try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
    #expect(SessionExportLayout.existingExport(folder: folder, session: session) == .none)

    try FileManager.default.removeItem(at: audio)
    try FileManager.default.createSymbolicLink(at: audio, withDestinationURL: outsideAudio)
    #expect(SessionExportLayout.existingExport(folder: folder, session: session) == .none)

    try FileManager.default.removeItem(at: transcript)
    try FileManager.default.copyItem(at: outside, to: transcript)
    #expect(SessionExportLayout.existingExport(folder: folder, session: session) == .none)

    try FileManager.default.removeItem(at: audio)
    try FileManager.default.copyItem(at: outsideAudio, to: audio)
    #expect(SessionExportLayout.existingExport(folder: folder, session: session) == .current)
}

@Test
func existingExportMatchesOnlyWhenTheTranscriptIsTheCurrentOne() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let audioSource = try #require(session.audioSource)
    #expect(SessionExportLayout.existingExport(folder: fixture.exportRoot.appending(path: "none"), session: session) == .none)

    let folder = try SessionExporter().export(session: session, to: fixture.resolvedExportRoot).folder
    #expect(SessionExportLayout.existingExport(folder: folder, session: session) == .current)

    try Data("an older version".utf8).write(to: folder.appending(path: "transcript.txt"))
    #expect(SessionExportLayout.existingExport(folder: folder, session: session) == .unconfirmed)
    // The older files are never removed.
    #expect(SessionExportLayout.isCompleteExport(folder: folder, audioSource: audioSource))
    #expect(try String(contentsOf: folder.appending(path: "transcript.txt"), encoding: .utf8) == "an older version")
}

#if os(Windows)
@Test
func destinationPathKeepsWindowsPathShapes() throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let drivePath = fixture.root.path.replacingOccurrences(of: "/", with: "\\")
    let extendedPath = "\\\\?\\" + drivePath
    var longPath = extendedPath
    while longPath.count <= 300 {
        longPath += "\\long-component-for-export-destination"
        try createExtendedWindowsDirectory(longPath)
    }
    func spelled(_ path: String) -> String { URL(fileURLWithPath: path, isDirectory: true).path }

    #expect(try ExportDestinationPath.resolve(drivePath).url.path == spelled(drivePath))
    #expect(try ExportDestinationPath.resolve(drivePath.replacingOccurrences(of: "\\", with: "/")).url.path == spelled(drivePath))
    for path in [extendedPath, longPath] {
        #expect(try ExportDestinationPath.resolve(path).url.path == spelled(path))
        #expect(try ExportDestinationPath.resolve(path + "\\missing").url.path == spelled(path + "\\missing"))
        #expect(try ExportDestinationPath.resolve(path + "\\gone\\..\\.\\missing").url.path == spelled(path + "\\missing"))
    }
    #expect(FileManager.default.fileExists(atPath: try ExportDestinationPath.resolve(longPath).url.path))
}
#endif

#if !os(Windows)
private func canonicalPath(_ url: URL) throws -> String {
    let pointer = try #require(url.path.withCString { realpath($0, nil) })
    defer { free(pointer) }
    return String(cString: pointer)
}

@Test
func destinationPathAppliesDotDotAfterExpandingAnExistingSymlink() throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let real = fixture.root.appending(path: "real", directoryHint: .isDirectory)
    let sub = real.appending(path: "sub", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
    let link = fixture.root.appending(path: "link", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sub)

    let resolved = try ExportDestinationPath.resolve(link.path + "/../missing").url
    let realPath = try canonicalPath(real)

    #expect(resolved.path == realPath + "/missing")
}

@Test
func destinationPathExpandsDanglingAndRelativeSymlinks() throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let real = fixture.root.appending(path: "real", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    let dangling = fixture.root.appending(path: "dangling", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: real.appending(path: "dest"))
    let relative = real.appending(path: "relative", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(atPath: relative.path, withDestinationPath: "dest/../other")
    let realPath = try canonicalPath(real)

    #expect(try ExportDestinationPath.resolve(dangling.path + "/nested").url.path == realPath + "/dest/nested")
    #expect(try ExportDestinationPath.resolve(relative.path).url.path == realPath + "/other")
}

@Test
func destinationPathRejectsASymlinkLoop() throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let loop = fixture.root.appending(path: "loop", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(atPath: loop.path, withDestinationPath: loop.path)

    #expect(throws: ExportDestinationPathError.tooManySymbolicLinks(path: loop.path)) {
        try ExportDestinationPath.resolve(loop.path)
    }
}

@Test
func exportThroughADanglingSymlinkDestinationWritesToItsTarget() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let target = fixture.root.appending(path: "target", directoryHint: .isDirectory)
    let link = fixture.root.appending(path: "dest-link", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

    let folder = try SessionExporter().export(session: session, to: ExportDestinationPath.resolve(link.path)).folder
    let rootPath = try canonicalPath(fixture.root)

    #expect(folder.deletingLastPathComponent().path == rootPath + "/target")
    #expect(SessionExportLayout.existingExport(folder: folder, session: session) == .current)
}
#endif

#if !os(Windows)
@Test
func destinationPathResumesResolvingLinksAfterLeavingMissingComponents() async throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let session = try await fixture.writeLiveSession()
    let real = fixture.root.appending(path: "real", directoryHint: .isDirectory)
    let target = fixture.root.appending(path: "target", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    let destLink = real.appending(path: "dest-link", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(at: destLink, withDestinationURL: target)
    let missing = real.appending(path: "missing-one").appending(path: "missing-two")
    let dangling = fixture.root.appending(path: "dangling", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: missing)
    let relative = real.appending(path: "relative", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(atPath: relative.path, withDestinationPath: "missing-one/missing-two/../../dest-link")
    let expected = try ExportDestinationPath.resolve(target.path).url.path

    #expect(try ExportDestinationPath.resolve(destLink.path).url.path == expected)
    #expect(try ExportDestinationPath.resolve(dangling.path + "/../../dest-link").url.path == expected)
    #expect(try ExportDestinationPath.resolve(relative.path).url.path == expected)
    let folder = try SessionExporter().export(
        session: session, to: ExportDestinationPath.resolve(dangling.path + "/../../dest-link")
    ).folder
    #expect(folder.deletingLastPathComponent().path == expected)
    #expect(SessionExportLayout.existingExport(folder: folder, session: session) == .current)
}
#endif

#if os(macOS)
@Test
func destinationPathKeepsThePhysicalTemporaryDirectory() throws {
    let fromTemporary = try ExportDestinationPath.resolve("/tmp").url
    let fromPhysical = try ExportDestinationPath.resolve("/private/tmp").url
    #expect(fromTemporary.path == "/private/tmp")
    #expect(fromPhysical.path == "/private/tmp")
    let child = fromPhysical.appending(path: "destination-path-\(UUID())", directoryHint: .isDirectory)
    #expect(try SessionFileAccess.isDirectoryIfPresent(child, relativeTo: fromPhysical) == nil)
}
#endif

#if !os(Windows)
@Test(.enabled(if: geteuid() != 0, "POSIX permission checks require a non-root process."))
func destinationPathPropagatesPathSearchPermissionFailure() throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let locked = fixture.root.appending(path: "locked", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
    let error = try #require(throws: NSError.self) {
        try ExportDestinationPath.resolve(locked.appending(path: "missing").path)
    }
    #expect(error.domain == NSPOSIXErrorDomain)
    #expect(error.code == Int(EACCES))
}
#endif

@Test(arguments: ["/child", "/../destination", "/."])
func destinationPathRejectsARegularFileAsAnIntermediateComponent(_ suffix: String) throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let file = fixture.root.appending(path: "regular-file")
    try Data("file".utf8).write(to: file)
    #expect(throws: (any Error).self) { try ExportDestinationPath.resolve(file.path + suffix) }
}

#if os(Windows)
@Test
func destinationPathUsesTheSpecifiedDrivesCurrentDirectory() throws {
    let current = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let drive = String(current.path.prefix(2))
    let child = "missing-\(UUID())"
    #expect(try ExportDestinationPath.resolve(drive).url.path == current.path)
    #expect(try ExportDestinationPath.resolve(drive + child).url.path
        == current.appending(path: child, directoryHint: .isDirectory).path)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_AMBIENT_JEV_TEST_SECOND_DRIVE"] != nil))
func destinationPathResolvesRootRelativeLinksOnTheLinkDrive() throws {
    let rootPath = try #require(ProcessInfo.processInfo.environment["MAC_AMBIENT_JEV_TEST_SECOND_DRIVE"])
    let root = URL(fileURLWithPath: rootPath, isDirectory: true)
    try #require(FileManager.default.fileExists(atPath: root.path))
    let drive = String(root.path.prefix(2))
    let currentDrive = String(FileManager.default.currentDirectoryPath.prefix(2))
    try #require(drive.caseInsensitiveCompare(currentDrive) != .orderedSame)
    let fixture = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: fixture) }
    try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
    let target = fixture.appending(path: "real-target", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    let marker = target.appending(path: "marker")
    try Data("marker".utf8).write(to: marker)
    let link = fixture.appending(path: "root-relative", directoryHint: .isDirectory)
    let rootedTarget = String(target.path.replacingOccurrences(of: "/", with: "\\").dropFirst(2))
    let nativeLink = link.path.replacingOccurrences(of: "/", with: "\\")
    try createWindowsDirectorySymlink(nativeLink, target: rootedTarget)
    #expect(FileManager.default.fileExists(atPath: link.appending(path: "marker").path))
    #expect(try ExportDestinationPath.resolve(link.appending(path: "marker").path).url.path == marker.path)
}

@Test
func destinationPathPreservesTheDosDeviceNamespace() throws {
    let fixture = try ExportFixture()
    defer { fixture.cleanUp() }
    let terminal = fixture.root.appending(path: "terminal", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: terminal, withIntermediateDirectories: true)
    let root = fixture.root.path.replacingOccurrences(of: "/", with: "\\")
    let device = "\\\\.\\" + root + "\\terminal."
    let resolved = try ExportDestinationPath.resolve(device).url
    #expect(resolved.path.hasPrefix("//./"))
    #expect(resolved.path == URL(fileURLWithPath: device, isDirectory: true).path)
    #expect(FileManager.default.fileExists(atPath: resolved.path))
}

@Test(arguments: [#"\\localhost"#, #"\\\localhost\C$"#])
func destinationPathRejectsMalformedUNCRoots(_ path: String) throws {
    #expect(throws: (any Error).self) { try ExportDestinationPath.resolve(path) }
}
#endif
