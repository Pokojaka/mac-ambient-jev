import Foundation
import Testing
@testable import MacAmbientJevCore
@testable import MacAmbientJevReadSessions

@Suite(.timeLimit(.minutes(10)))
struct ReadSessionsValidationTests {
    private func refusal(_ arguments: [String]) throws -> ReadSessionsError {
        do {
            _ = try ReadSessionsCommand.run(arguments: arguments)
        } catch let error as ReadSessionsError {
            return error
        }
        throw FixtureError.noGeneration
    }

    private func sessionState(_ root: URL, _ id: UUID) throws -> String? {
        let listed = try JSONSerialization.jsonObject(
            with: ReadSessionsCommand.run(arguments: ["sessions", "--root", root.path])
        ) as? [String: Any]
        let entries = try #require(listed?["sessions"] as? [[String: Any]])
        return entries.first { $0["session_id"] as? String == id.uuidString.lowercased() }?["state"] as? String
    }

    @Test func emptyRootIsAUsageError() throws {
        for command in [["sessions"], ["transcript", UUID().uuidString]] {
            let failure = try refusal(command + ["--root", ""])
            guard case .usage = failure else {
                Issue.record("expected a usage error, got \(failure)")
                return
            }
            #expect(failure.exitCode == 2)
        }
    }

    @Test func transcriptRefusesWhatTheExportValidationRejects() async throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }

        // Case 1: Decision runs declared in pipeline.started, started, NOT completed, yet metadata says .complete.
        let idIncompleteDecision = UUID()
        let session1 = try fixture.makeSession(id: idIncompleteDecision, createdAt: 1_700_000_900, audioFrames: 900)
        let writer1 = try SessionWriter(sessionURL: session1)
        let runs1 = ActiveRuns(segmentation: "seg", asr: "asr", clauseBoundary: "cb", contentPriority: "cp")
        let gen1 = PipelineGeneration(
            id: UUID(), runs: runs1, sampleRate: 1_000,
            segmentationProvenance: fixtureProvenance, asrProvenance: fixtureProvenance
        )
        try await writer1.append(gen1.startEvent(sessionID: idIncompleteDecision))
        for (stage, runID) in [
            (ProcessingStage.segmentation, "seg"),
            (.asr, "asr"),
            (.clauseBoundary, "cb"),
            (.contentPriority, "cp"),
        ] {
            try await writer1.append(EventDraft(
                eventType: "processing.run.started", sessionID: idIncompleteDecision, processingRunID: runID,
                payload: ProcessingRunStartedPayload(stage: stage, provenance: fixtureProvenance)
            ))
        }
        let seg1 = SegmentReference(segmentationRunID: "seg", segmentID: "s01", speechRanges: [0..<900])
        try await writer1.append(EventDraft.segmentCreated(sessionID: idIncompleteDecision, segment: seg1))
        try await writer1.append(EventDraft(
            eventType: "segmentation.input.sealed", sessionID: idIncompleteDecision, segmentationRunID: "seg",
            payload: SegmentationInputSealedPayload(frameCount: 900)
        ))
        try await writer1.append(EventDraft(
            eventType: "segmentation.completed", sessionID: idIncompleteDecision, segmentationRunID: "seg",
            payload: SegmentationCompletedPayload(consumedFrames: 900, segmentCount: 1)
        ))
        try await writer1.append(EventDraft(
            eventType: "processing.run.completed", sessionID: idIncompleteDecision, processingRunID: "seg",
            payload: ProcessingRunCompletedPayload(stage: .segmentation, succeeded: true, completedCount: 1, failedCount: 0)
        ))
        try await writer1.append(EventDraft(
            eventType: "asr.completed", sessionID: idIncompleteDecision, processingRunID: "asr",
            segmentationRunID: "seg", segmentID: seg1.segmentID,
            sourceStartFrame: seg1.startFrame, sourceEndFrame: seg1.endFrame,
            payload: ASRCompletedEventPayload(text: "えーとテストです", detectedLanguage: "ja", provenance: fixtureProvenance)
        ))
        try await writer1.append(EventDraft(
            eventType: "processing.run.completed", sessionID: idIncompleteDecision, processingRunID: "asr",
            payload: ProcessingRunCompletedPayload(stage: .asr, succeeded: true, completedCount: 1, failedCount: 0)
        ))
        // Intentionally NO clause_boundaries.assessed, NO processing.run.completed for cb/cp!
        try ProcessingMetadataStore(sessionURL: session1).save(
            ProcessingMetadata(generationID: gen1.id, state: .complete, failureReason: nil)
        )

        let expected = try validatorMessage(session1, idIncompleteDecision, frameCount: 900)
        try expectRefused(fixture.root, idIncompleteDecision, detail: expected)

        // Case 2: Audio has 48_000 frames (3s), but segmentation only sealed 900 frames.
        let idPartialAudio = UUID()
        let session2 = try await fixture.makeProcessedSession(
            id: idPartialAudio, createdAt: 1_700_000_800, texts: ["先頭だけ"], state: .complete
        )
        try fixture.writeAudio(frames: 48_000, to: session2)

        let expectedPartial = try validatorMessage(session2, idPartialAudio, frameCount: 48_000)
        try expectRefused(fixture.root, idPartialAudio, detail: expectedPartial)
    }

    private func validatorMessage(_ session: URL, _ id: UUID, frameCount: Int64) throws -> String {
        do {
            _ = try EventLogTranscriptReader().validateCompletion(
                eventsURL: session.appending(path: "events.jsonl"), sessionID: id, frameCount: frameCount
            )
        } catch {
            return error.localizedDescription
        }
        throw FixtureError.noGeneration
    }

    private func expectRefused(_ root: URL, _ id: UUID, detail expected: String) throws {
        guard case .transcriptUnavailable(_, let state, let detail) = try refusal(["transcript", id.uuidString, "--root", root.path]) else {
            Issue.record("expected a transcript refusal")
            return
        }
        #expect(state == "corrupted")
        #expect(detail == expected)
        #expect(try sessionState(root, id) == "corrupted")
    }

    @Test func transcriptOfAnUnreadableFolderReportsStateUnreadable() async throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }
        let id = UUID()
        let session = try await fixture.makeProcessedSession(id: id, texts: ["完了"], state: .complete)
        let badName = fixture.root.appending(path: "bad-folder-name", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: session, to: badName)

        let listedData = try ReadSessionsCommand.run(arguments: ["sessions", "--root", fixture.root.path])
        let listedObj = try #require(JSONSerialization.jsonObject(with: listedData) as? [String: Any])
        let listed = try #require(listedObj["sessions"] as? [[String: Any]])
        #expect(listed.first?["state"] as? String == "unreadable")
        #expect(listed.first?["session_id"] as? String == id.uuidString.lowercased())

        do {
            _ = try ReadSessionsCommand.run(arguments: ["transcript", id.uuidString, "--root", fixture.root.path])
            Issue.record("transcript must fail for unreadable session")
        } catch {
            guard case .transcriptUnavailable(_, let state, let detail)? = error as? ReadSessionsError else {
                Issue.record("expected ReadSessionsError.transcriptUnavailable(state: unreadable), got \(type(of: error)): \(error.localizedDescription)")
                return
            }
            #expect(state == "unreadable")
            #expect(detail?.isEmpty == false)
        }
    }
}
