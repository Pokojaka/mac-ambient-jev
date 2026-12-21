import Foundation
import Testing
@testable import MacAmbientJevCore
@testable import MacAmbientJevReadSessions

@Suite(.timeLimit(.minutes(10)))
struct SessionsLogSnapshotTests {
    /// `sessions` must derive state and transcript presence from one log snapshot.
    @Test func sessionsKeepsStateAndTranscriptConsistentWhileEventsAreReplaced() async throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }

        let id = UUID()
        let session = try fixture.makeSession(id: id, createdAt: 1_700_000_800, audioFrames: 48_000)
        let sessionEventsURL = session.appending(path: "events.jsonl")

        let genID = UUID()
        do {
            let writer = try SessionWriter(sessionURL: session)
            let runs = ActiveRuns(segmentation: "seg-bad", asr: "asr-bad", clauseBoundary: nil, contentPriority: nil)
            let generation = PipelineGeneration(
                id: genID, runs: runs, sampleRate: 1_000,
                segmentationProvenance: fixtureProvenance, asrProvenance: fixtureProvenance
            )
            try await writer.append(generation.startEvent(sessionID: id))
            try await writer.append(EventDraft(
                eventType: "processing.run.started", sessionID: id, processingRunID: "seg-bad",
                payload: ProcessingRunStartedPayload(stage: .segmentation, provenance: fixtureProvenance)
            ))
            try await writer.append(EventDraft(
                eventType: "processing.run.started", sessionID: id, processingRunID: "asr-bad",
                payload: ProcessingRunStartedPayload(stage: .asr, provenance: fixtureProvenance)
            ))
            let segment = SegmentReference(segmentationRunID: "seg-bad", segmentID: "s01", speechRanges: [0..<900])
            try await writer.append(EventDraft.segmentCreated(sessionID: id, segment: segment))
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
                segmentationRunID: "seg-bad", segmentID: segment.segmentID,
                sourceStartFrame: segment.startFrame, sourceEndFrame: segment.endFrame,
                payload: ASRCompletedEventPayload(text: "壊れた旧世代", detectedLanguage: "ja", provenance: fixtureProvenance)
            ))
            try await writer.append(EventDraft(
                eventType: "processing.run.completed", sessionID: id, processingRunID: "asr-bad",
                payload: ProcessingRunCompletedPayload(stage: .asr, succeeded: true, completedCount: 1, failedCount: 0)
            ))
        }
        let invalidBytes = try Data(contentsOf: sessionEventsURL)

        try FileManager.default.removeItem(at: sessionEventsURL)
        do {
            let writer = try SessionWriter(sessionURL: session)
            let runs = ActiveRuns(segmentation: "seg-ok", asr: "asr-ok", clauseBoundary: nil, contentPriority: nil)
            let generation = PipelineGeneration(
                id: genID, runs: runs, sampleRate: 1_000,
                segmentationProvenance: fixtureProvenance, asrProvenance: fixtureProvenance
            )
            try await writer.append(generation.startEvent(sessionID: id))
            try await writer.append(EventDraft(
                eventType: "processing.run.started", sessionID: id, processingRunID: "seg-ok",
                payload: ProcessingRunStartedPayload(stage: .segmentation, provenance: fixtureProvenance)
            ))
            try await writer.append(EventDraft(
                eventType: "processing.run.started", sessionID: id, processingRunID: "asr-ok",
                payload: ProcessingRunStartedPayload(stage: .asr, provenance: fixtureProvenance)
            ))
            try await writer.append(EventDraft(
                eventType: "segmentation.input.sealed", sessionID: id, segmentationRunID: "seg-ok",
                payload: SegmentationInputSealedPayload(frameCount: 48_000)
            ))
            try await writer.append(EventDraft(
                eventType: "segmentation.completed", sessionID: id, segmentationRunID: "seg-ok",
                payload: SegmentationCompletedPayload(consumedFrames: 48_000, segmentCount: 0)
            ))
            try await writer.append(EventDraft(
                eventType: "processing.run.completed", sessionID: id, processingRunID: "seg-ok",
                payload: ProcessingRunCompletedPayload(stage: .segmentation, succeeded: true, completedCount: 0, failedCount: 0)
            ))
            try await writer.append(EventDraft(
                eventType: "processing.run.completed", sessionID: id, processingRunID: "asr-ok",
                payload: ProcessingRunCompletedPayload(stage: .asr, succeeded: true, completedCount: 0, failedCount: 0)
            ))
        }
        let validSilentBytes = try Data(contentsOf: sessionEventsURL)

        try ProcessingMetadataStore(sessionURL: session).save(
            ProcessingMetadata(generationID: genID, state: .complete, failureReason: nil)
        )

        func runSessionsEntry() throws -> [String: Any] {
            let data = try ReadSessionsCommand.run(arguments: ["sessions", "--root", fixture.root.path])
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let entries = try #require(object["sessions"] as? [[String: Any]])
            return try #require(entries.first)
        }

        try invalidBytes.write(to: sessionEventsURL, options: .atomic)
        let invalidSolo = try runSessionsEntry()
        #expect(invalidSolo["state"] as? String == "corrupted")
        #expect(invalidSolo["has_transcript"] as? Bool == false)

        try validSilentBytes.write(to: sessionEventsURL, options: .atomic)
        let validSolo = try runSessionsEntry()
        #expect(validSolo["state"] as? String == "complete")
        #expect(validSolo["has_transcript"] as? Bool == false)

        let swapper = Task.detached {
            var toggle = false
            while !Task.isCancelled {
                let bytes = toggle ? validSilentBytes : invalidBytes
                // Windows refuses to replace a file another thread has open; that swap is skipped.
                try? bytes.write(to: sessionEventsURL, options: .atomic)
                toggle.toggle()
            }
        }
        defer { swapper.cancel() }

        var inconsistentPair: (state: String, hasTranscript: Bool)?
        for _ in 1...3000 {
            let entry = try runSessionsEntry()
            let state = try #require(entry["state"] as? String)
            let hasTranscript = try #require(entry["has_transcript"] as? Bool)
            if !(state == "complete" || state == "corrupted") || hasTranscript {
                inconsistentPair = (state, hasTranscript)
                break
            }
        }
        swapper.cancel()
        await swapper.value
        #expect(
            inconsistentPair.map { "\($0.state), \($0.hasTranscript)" } == nil,
            "first inconsistent pair: \(String(describing: inconsistentPair))"
        )
    }
}
