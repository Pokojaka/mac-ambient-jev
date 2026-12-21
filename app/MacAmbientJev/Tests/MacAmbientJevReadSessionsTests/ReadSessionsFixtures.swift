import Foundation
@testable import MacAmbientJevCore

/// A temporary sessions root, removed with `remove()`.
struct ReadSessionsFixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "read-sessions-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    /// A recording session with `audioFrames` frames of audio and no events yet.
    @discardableResult
    func makeSession(
        id: UUID = UUID(), createdAt: TimeInterval = 1_700_000_000, source: SessionSource = .recording(.microphone),
        audioFrames: Int64 = 1
    ) throws -> URL {
        let paths = AppPaths(applicationSupportURL: root, cacheURL: root, sessionsRootOverride: root)
        let session = try SessionBootstrapper(fileManager: .default).createSession(
            paths: paths, sessionID: id, source: source,
            createdAt: Date(timeIntervalSince1970: createdAt), timeZone: TimeZone(secondsFromGMT: 0)!
        )
        try writeAudio(frames: audioFrames, to: session)
        return session
    }

    /// Replaces the session's processing audio with `frames` frames of silence.
    func writeAudio(frames: Int64, to session: URL) throws {
        let processing = session.appending(path: "audio/processing", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: processing, withIntermediateDirectories: true)
        let filename = "chunk-000000.f32le"
        try Data(count: Int(frames) * 4).write(to: processing.appending(path: filename))
        try Data().write(to: processing.appending(path: DurableAudioWriter.chunkIndexFilename))
        try Data().write(to: processing.appending(path: DurableAudioWriter.gapEventsFilename))
        try JSONEncoder().encode(AudioCheckpoint(
            committedFrames: frames, sampleRate: CanonicalAudio.sampleRate, channelCount: 1, sampleFormat: .float32LE,
            chunkFiles: [filename], chunkFrameCounts: [Int(frames)], gapEvents: []
        )).write(to: processing.appending(path: DurableAudioWriter.checkpointFilename))
    }

    /// A session whose recognition finished, with the given processing state saved.
    @discardableResult
    func makeProcessedSession(
        id: UUID = UUID(), createdAt: TimeInterval = 1_700_000_000, texts: [String], state: ProcessingMetadata.State?,
        failureReason: String? = nil
    ) async throws -> URL {
        let session = try makeSession(id: id, createdAt: createdAt)
        let sealed = try await writeRecognizedTranscript(texts, to: session, sessionID: id)
        try writeAudio(frames: sealed, to: session)
        if let state {
            try ProcessingMetadataStore(sessionURL: session).save(ProcessingMetadata(
                generationID: try storedGenerationID(session, id), state: state, failureReason: failureReason
            ))
        }
        return session
    }

    func storedGenerationID(_ session: URL, _ id: UUID) throws -> UUID {
        guard let stored = try EventLogTranscriptReader().read(
            eventsURL: session.appending(path: "events.jsonl"), sessionID: id
        ) else { throw FixtureError.noGeneration }
        return stored.state.generation.id
    }
}

enum FixtureError: Error { case noGeneration }

let fixtureRuns = ActiveRuns(segmentation: "seg", asr: "asr")
let fixtureProvenance = RunProvenance(engine: "test", model: nil, version: "1", configuration: [:])

/// Starts a generation with one segment per text. Segments are 900 ms long at one per second.
func startGeneration(writer: SessionWriter, sessionID: UUID, segmentCount: Int) async throws -> [SegmentReference] {
    let generation = PipelineGeneration(
        id: UUID(), runs: fixtureRuns, sampleRate: 1_000,
        segmentationProvenance: fixtureProvenance, asrProvenance: fixtureProvenance
    )
    try await writer.append(generation.startEvent(sessionID: sessionID))
    for (stage, runID) in [(ProcessingStage.segmentation, "seg"), (.asr, "asr")] {
        try await writer.append(EventDraft(
            eventType: "processing.run.started", sessionID: sessionID, processingRunID: runID,
            payload: ProcessingRunStartedPayload(stage: stage, provenance: fixtureProvenance)
        ))
    }
    return (0..<segmentCount).map { (index: Int) -> SegmentReference in
        let start = Int64(index) * 1_000
        let speech: Range<Int64> = start..<(start + 900)
        return SegmentReference(
            segmentationRunID: "seg", segmentID: String(format: "s%02d", index + 1), speechRanges: [speech]
        )
    }
}

func appendSegmentAndText(
    writer: SessionWriter, sessionID: UUID, segment: SegmentReference, text: String
) async throws {
    try await writer.append(EventDraft.segmentCreated(sessionID: sessionID, segment: segment))
    try await writer.append(EventDraft(
        eventType: "asr.completed", sessionID: sessionID, processingRunID: "asr",
        segmentationRunID: "seg", segmentID: segment.segmentID,
        sourceStartFrame: segment.startFrame, sourceEndFrame: segment.endFrame,
        payload: ASRCompletedEventPayload(text: text, detectedLanguage: "ja", provenance: fixtureProvenance)
    ))
}

/// A fully recognized generation: every segment has its ASR text and both runs completed. Returns the
/// number of frames the segmentation input sealed, which the saved audio must have.
@discardableResult
func writeRecognizedTranscript(_ texts: [String], to session: URL, sessionID: UUID) async throws -> Int64 {
    let writer = try SessionWriter(sessionURL: session)
    let segments = try await startGeneration(writer: writer, sessionID: sessionID, segmentCount: texts.count)
    for segment in segments {
        try await writer.append(EventDraft.segmentCreated(sessionID: sessionID, segment: segment))
    }
    let sealed = segments.last?.endFrame ?? 1
    try await writer.append(EventDraft(
        eventType: "segmentation.input.sealed", sessionID: sessionID, segmentationRunID: "seg",
        payload: SegmentationInputSealedPayload(frameCount: sealed)
    ))
    try await writer.append(EventDraft(
        eventType: "segmentation.completed", sessionID: sessionID, segmentationRunID: "seg",
        payload: SegmentationCompletedPayload(consumedFrames: sealed, segmentCount: segments.count)
    ))
    try await writer.append(EventDraft(
        eventType: "processing.run.completed", sessionID: sessionID, processingRunID: "seg",
        payload: ProcessingRunCompletedPayload(stage: .segmentation, succeeded: true, completedCount: segments.count, failedCount: 0)
    ))
    for (segment, text) in zip(segments, texts) {
        try await writer.append(EventDraft(
            eventType: "asr.completed", sessionID: sessionID, processingRunID: "asr",
            segmentationRunID: "seg", segmentID: segment.segmentID,
            sourceStartFrame: segment.startFrame, sourceEndFrame: segment.endFrame,
            payload: ASRCompletedEventPayload(text: text, detectedLanguage: "ja", provenance: fixtureProvenance)
        ))
    }
    try await writer.append(EventDraft(
        eventType: "processing.run.completed", sessionID: sessionID, processingRunID: "asr",
        payload: ProcessingRunCompletedPayload(stage: .asr, succeeded: true, completedCount: texts.count, failedCount: 0)
    ))
    return sealed
}

/// Every file under `root` with its bytes and modification date.
struct StoreSnapshot: Equatable {
    struct Entry: Equatable {
        let data: Data?
        let modified: Date?
    }
    let entries: [String: Entry]

    init(_ root: URL) throws {
        var entries: [String: Entry] = [:]
        let base = root.resolvingSymlinksInPath().path
        guard let enumerator = FileManager.default.enumerator(
            at: root.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey]
        ) else { throw FixtureError.noGeneration }
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            let relative = String(url.resolvingSymlinksInPath().path.dropFirst(base.count))
            entries[relative] = Entry(
                data: values.isDirectory == true ? nil : try Data(contentsOf: url),
                modified: values.contentModificationDate
            )
        }
        self.entries = entries
    }
}
