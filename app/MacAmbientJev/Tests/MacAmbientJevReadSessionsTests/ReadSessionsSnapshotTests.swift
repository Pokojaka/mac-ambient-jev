import Foundation
import Testing
@testable import MacAmbientJevCore
@testable import MacAmbientJevReadSessions

@Suite(.timeLimit(.minutes(10)))
struct ReadSessionsSnapshotTests {
    /// 完了検証に失敗して `state: "corrupted"` と報告されるセッションは `has_transcript: false` を返す。
    @Test func sessionsReportsNoTranscriptForASessionWhoseCompletionValidationFails() async throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }
        let id = UUID()
        let session = try await fixture.makeProcessedSession(
            id: id, createdAt: 1_700_000_800, texts: ["先頭だけ"], state: .complete
        )
        // Audio is longer than sealed segmentation frames -> validateCompletion fails -> state becomes corrupted
        try fixture.writeAudio(frames: 48_000, to: session)

        let data = try ReadSessionsCommand.run(arguments: ["sessions", "--root", fixture.root.path])
        let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entries = try #require(obj["sessions"] as? [[String: Any]])
        let entry = try #require(entries.first)
        #expect(entry["state"] as? String == "corrupted")
        #expect(entry["has_transcript"] as? Bool == false)
    }

    /// `transcript` は 1 回の読み取りから表示行と完了検証を作るので、読み取りの間にログが置き換わっても、
    /// 完了検証に通らない世代の行を最終として出力しない。
    @Test func transcriptNeverOutputsRowsOfALogThatFailsCompletionWhileTheLogIsReplaced() async throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }

        // Build two event logs for the same sessionID:
        // (1) invalid/partial log: sealed 900 frames while audio has 48_000 frames, text = "壊れた旧世代"
        // (2) valid/complete log: sealed 48_000 frames matching audio, text = "正常な新世代"
        let id = UUID()
        let session = try fixture.makeSession(id: id, createdAt: 1_700_000_800, audioFrames: 48_000)

        let invalidEventsURL = fixture.root.appending(path: "invalid-events.jsonl")
        let validEventsURL = fixture.root.appending(path: "valid-events.jsonl")
        let sessionEventsURL = session.appending(path: "events.jsonl")

        // Create invalid log (900 frames sealed, audio is 48_000 frames)
        let invalidGenID: UUID
        do {
            let writer = try SessionWriter(sessionURL: session)
            let runs = ActiveRuns(segmentation: "seg-bad", asr: "asr-bad", clauseBoundary: nil, contentPriority: nil)
            let gen = PipelineGeneration(
                id: UUID(), runs: runs, sampleRate: 1_000,
                segmentationProvenance: fixtureProvenance, asrProvenance: fixtureProvenance
            )
            invalidGenID = gen.id
            try await writer.append(gen.startEvent(sessionID: id))
            try await writer.append(EventDraft(
                eventType: "processing.run.started", sessionID: id, processingRunID: "seg-bad",
                payload: ProcessingRunStartedPayload(stage: .segmentation, provenance: fixtureProvenance)
            ))
            try await writer.append(EventDraft(
                eventType: "processing.run.started", sessionID: id, processingRunID: "asr-bad",
                payload: ProcessingRunStartedPayload(stage: .asr, provenance: fixtureProvenance)
            ))
            let seg = SegmentReference(segmentationRunID: "seg-bad", segmentID: "s01", speechRanges: [0..<900])
            try await writer.append(EventDraft.segmentCreated(sessionID: id, segment: seg))
            try await writer.append(EventDraft(
                eventType: "segmentation.input.sealed", sessionID: id, segmentationRunID: "seg-bad",
                payload: SegmentationInputSealedPayload(frameCount: 900)
            ))
            try await writer.append(EventDraft(
                eventType: "segmentation.completed", sessionID: id, segmentationRunID: "seg-bad",
                payload: SegmentationCompletedPayload(consumedFrames: 900, segmentCount: 1)
            ))
            try await writer.append(EventDraft(
                eventType: "processing.run.completed", sessionID: id, processingRunID: "seg-bad",
                payload: ProcessingRunCompletedPayload(stage: .segmentation, succeeded: true, completedCount: 1, failedCount: 0)
            ))
            try await writer.append(EventDraft(
                eventType: "asr.completed", sessionID: id, processingRunID: "asr-bad",
                segmentationRunID: "seg-bad", segmentID: seg.segmentID,
                sourceStartFrame: seg.startFrame, sourceEndFrame: seg.endFrame,
                payload: ASRCompletedEventPayload(text: "壊れた旧世代", detectedLanguage: "ja", provenance: fixtureProvenance)
            ))
            try await writer.append(EventDraft(
                eventType: "processing.run.completed", sessionID: id, processingRunID: "asr-bad",
                payload: ProcessingRunCompletedPayload(stage: .asr, succeeded: true, completedCount: 1, failedCount: 0)
            ))
        }
        let invalidBytes = try Data(contentsOf: sessionEventsURL)
        try invalidBytes.write(to: invalidEventsURL)

        // Create valid log (48_000 frames sealed, matching audio) in a fresh events.jsonl
        try FileManager.default.removeItem(at: sessionEventsURL)
        let validGenID: UUID
        do {
            let writer = try SessionWriter(sessionURL: session)
            let runs = ActiveRuns(segmentation: "seg-ok", asr: "asr-ok", clauseBoundary: nil, contentPriority: nil)
            let gen = PipelineGeneration(
                id: invalidGenID,
                runs: runs, sampleRate: 1_000,
                segmentationProvenance: fixtureProvenance, asrProvenance: fixtureProvenance
            )
            validGenID = gen.id
            try await writer.append(gen.startEvent(sessionID: id))
            try await writer.append(EventDraft(
                eventType: "processing.run.started", sessionID: id, processingRunID: "seg-ok",
                payload: ProcessingRunStartedPayload(stage: .segmentation, provenance: fixtureProvenance)
            ))
            try await writer.append(EventDraft(
                eventType: "processing.run.started", sessionID: id, processingRunID: "asr-ok",
                payload: ProcessingRunStartedPayload(stage: .asr, provenance: fixtureProvenance)
            ))
            let seg = SegmentReference(segmentationRunID: "seg-ok", segmentID: "s01", speechRanges: [0..<48_000])
            try await writer.append(EventDraft.segmentCreated(sessionID: id, segment: seg))
            try await writer.append(EventDraft(
                eventType: "segmentation.input.sealed", sessionID: id, segmentationRunID: "seg-ok",
                payload: SegmentationInputSealedPayload(frameCount: 48_000)
            ))
            try await writer.append(EventDraft(
                eventType: "segmentation.completed", sessionID: id, segmentationRunID: "seg-ok",
                payload: SegmentationCompletedPayload(consumedFrames: 48_000, segmentCount: 1)
            ))
            try await writer.append(EventDraft(
                eventType: "processing.run.completed", sessionID: id, processingRunID: "seg-ok",
                payload: ProcessingRunCompletedPayload(stage: .segmentation, succeeded: true, completedCount: 1, failedCount: 0)
            ))
            try await writer.append(EventDraft(
                eventType: "asr.completed", sessionID: id, processingRunID: "asr-ok",
                segmentationRunID: "seg-ok", segmentID: seg.segmentID,
                sourceStartFrame: seg.startFrame, sourceEndFrame: seg.endFrame,
                payload: ASRCompletedEventPayload(text: "正常な新世代", detectedLanguage: "ja", provenance: fixtureProvenance)
            ))
            try await writer.append(EventDraft(
                eventType: "processing.run.completed", sessionID: id, processingRunID: "asr-ok",
                payload: ProcessingRunCompletedPayload(stage: .asr, succeeded: true, completedCount: 1, failedCount: 0)
            ))
        }
        let validBytes = try Data(contentsOf: sessionEventsURL)
        try validBytes.write(to: validEventsURL)
        try ProcessingMetadataStore(sessionURL: session).save(
            ProcessingMetadata(generationID: validGenID, state: .complete, failureReason: nil)
        )

        // Confirm standalone invalid log is refused
        try invalidBytes.write(to: sessionEventsURL, options: .atomic)
        #expect(throws: ReadSessionsError.self) {
            _ = try ReadSessionsCommand.run(arguments: ["transcript", id.uuidString, "--root", fixture.root.path])
        }

        // Race atomic swaps between invalidBytes and validBytes while running `transcript`
        let stop = LockedBox(false)
        let swapper = Task.detached {
            var toggle = false
            while !stop.get() {
                let bytes = toggle ? validBytes : invalidBytes
                try? bytes.write(to: sessionEventsURL, options: .atomic)
                toggle.toggle()
            }
        }
        defer { stop.set(true) }

        var leakedCorruptedRows = false
        for _ in 1...1500 {
            if let data = try? ReadSessionsCommand.run(arguments: ["transcript", id.uuidString, "--root", fixture.root.path]),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let lines = obj["lines"] as? [[String: Any]],
               lines.first?["text"] as? String == "壊れた旧世代" {
                leakedCorruptedRows = true
                break
            }
        }
        stop.set(true)
        await swapper.value
        #expect(!leakedCorruptedRows)
    }
}

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
}
