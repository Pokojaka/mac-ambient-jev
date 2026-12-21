import Foundation
import Testing
@testable import MacAmbientJevCore
@testable import MacAmbientJevReadSessions

@Suite("ReadSessionsTests")
struct ReadSessionsTests {
    private func json(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func sessions(_ root: URL) throws -> [[String: Any]] {
        let output = try json(ReadSessionsCommand.run(arguments: ["sessions", "--root", root.path]))
        #expect(output["schema"] as? Int == 1)
        return try #require(output["sessions"] as? [[String: Any]])
    }

    private func error(_ arguments: [String]) throws -> ReadSessionsError {
        do {
            _ = try ReadSessionsCommand.run(arguments: arguments)
        } catch let error as ReadSessionsError {
            return error
        }
        throw FixtureError.noGeneration
    }

    @Test
    func listsSessionsInEveryStateNewestFirst() async throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }
        let complete = UUID(), running = UUID(), paused = UUID(), failed = UUID(), fresh = UUID(), corrupted = UUID()
        let silent = UUID()
        // No decision runs were saved, so the optional decisions are still pending.
        try await fixture.makeProcessedSession(id: complete, createdAt: 1_700_000_700, texts: ["一つ目", "二つ目"], state: .complete)
        try await fixture.makeProcessedSession(id: silent, createdAt: 1_700_000_600, texts: [], state: .complete)
        try await fixture.makeProcessedSession(id: running, createdAt: 1_700_000_500, texts: ["録音中"], state: nil)
        try await fixture.makeProcessedSession(id: paused, createdAt: 1_700_000_400, texts: ["熱で停止"], state: .paused)
        try await fixture.makeProcessedSession(id: failed, createdAt: 1_700_000_300, texts: ["失敗"], state: .failed, failureReason: "decode failed")
        try fixture.makeSession(id: fresh, createdAt: 1_700_000_200, source: .imported(originalFilename: "lecture.wav"))
        let broken = try fixture.makeSession(id: corrupted, createdAt: 1_700_000_100)
        try Data("{broken".utf8).write(to: broken.appending(path: "processing_metadata.json"))
        let strayFolder = fixture.root.appending(path: "not-a-session", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: strayFolder, withIntermediateDirectories: false)

        let listed = try sessions(fixture.root)

        let byID = Dictionary(uniqueKeysWithValues: listed.compactMap { entry in
            (entry["session_id"] as? String).map { ($0, entry) }
        })
        #expect(byID[complete.uuidString.lowercased()]?["state"] as? String == "classification_pending")
        #expect(byID[complete.uuidString.lowercased()]?["has_transcript"] as? Bool == true)
        #expect(byID[silent.uuidString.lowercased()]?["state"] as? String == "complete")
        #expect(byID[silent.uuidString.lowercased()]?["has_transcript"] as? Bool == false)
        #expect(byID[running.uuidString.lowercased()]?["state"] as? String == "running")
        #expect(byID[paused.uuidString.lowercased()]?["state"] as? String == "paused")
        #expect(byID[failed.uuidString.lowercased()]?["state"] as? String == "failed")
        #expect(byID[failed.uuidString.lowercased()]?["detail"] as? String == "decode failed")
        #expect(byID[fresh.uuidString.lowercased()]?["state"] as? String == "not_processed")
        #expect(byID[corrupted.uuidString.lowercased()]?["state"] as? String == "corrupted")
        #expect(byID[corrupted.uuidString.lowercased()]?["detail"] as? String != nil)

        let readableIDs = listed.compactMap { $0["session_id"] as? String }
        #expect(readableIDs == [complete, silent, running, paused, failed, fresh, corrupted].map { $0.uuidString.lowercased() })
        let unreadable = try #require(listed.last)
        #expect(unreadable["folder"] as? String == "not-a-session")
        #expect(unreadable["state"] as? String == "unreadable")
        #expect(unreadable["session_id"] is NSNull)

        let first = try #require(listed.first)
        #expect(first["created_at"] as? String == "2023-11-14T22:25:00Z")
        #expect(first["duration_seconds"] as? Double == 1_900 / CanonicalAudio.sampleRate)
        let source = try #require(first["source"] as? [String: Any])
        #expect(source["kind"] as? String == "recording")
        #expect(source["capture_source"] as? String == "microphone")
        #expect(source["original_filename"] is NSNull)
        let imported = try #require(byID[fresh.uuidString.lowercased()]?["source"] as? [String: Any])
        #expect(imported["original_filename"] as? String == "lecture.wav")
    }

    @Test
    func transcriptOfAFinishedSessionEqualsTheAppMaterialization() async throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }
        let id = UUID()
        let session = try await fixture.makeProcessedSession(id: id, texts: ["こんにちは。", "次の発話です", "最後です"], state: .complete)

        let output = try json(ReadSessionsCommand.run(arguments: ["transcript", id.uuidString, "--root", fixture.root.path]))

        let read = try EventLogTranscriptReader().read(eventsURL: session.appending(path: "events.jsonl"), sessionID: id)
        let stored = try #require(read)
        let expected = try LiveTranscriptProjection().rows(
            for: TranscriptMaterializer(sampleRate: stored.state.generation.sampleRate)
                .materialize(events: stored.events, activeRuns: stored.state.runs)
        )
        #expect(expected.count == 3)
        #expect(output["schema"] as? Int == 1)
        #expect(output["session_id"] as? String == id.uuidString.lowercased())
        // Local recognition is final; only the optional decisions are still pending, as the app's export allows.
        #expect(output["state"] as? String == "classification_pending")
        let lines = try #require(output["lines"] as? [[String: Any]])
        #expect(lines.count == expected.count)
        for (line, row) in zip(lines, expected) {
            #expect(line["start_ms"] as? Int64 == row.startMilliseconds)
            #expect(line["end_ms"] as? Int64 == row.endMilliseconds)
            #expect(line["text"] as? String == row.text)
        }
        #expect(lines.map { $0["text"] as? String } == ["こんにちは。", "次の発話です", "最後です"])
        #expect(lines.map { $0["start_ms"] as? Int } == [0, 1000, 2000])
    }

    @Test
    func transcriptOfAFinishedSessionWithoutSpeechIsEmpty() async throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }
        let id = UUID()
        try await fixture.makeProcessedSession(id: id, texts: [], state: .complete)

        let output = try json(ReadSessionsCommand.run(arguments: ["transcript", id.uuidString, "--root", fixture.root.path]))

        #expect(output["state"] as? String == "complete")
        #expect((output["lines"] as? [Any])?.isEmpty == true)
    }

    @Test(arguments: [
        ("running", nil as ProcessingMetadata.State?, nil as String?),
        ("paused", .paused, nil),
        ("failed", .failed, "decode failed")
    ])
    func transcriptIsRefusedUntilProcessingFinished(
        expectedState: String, state: ProcessingMetadata.State?, failureReason: String?
    ) async throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }
        let id = UUID()
        try await fixture.makeProcessedSession(id: id, texts: ["途中"], state: state, failureReason: failureReason)

        let refusal = try error(["transcript", id.uuidString, "--root", fixture.root.path])

        #expect(refusal == .transcriptUnavailable(sessionID: id.uuidString.lowercased(), state: expectedState, detail: failureReason))
        #expect(refusal.exitCode == 1)
    }

    @Test
    func transcriptIsRefusedForASessionNotProcessedYetAndForCorruptedResults() async throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }
        let fresh = UUID(), corrupted = UUID()
        try fixture.makeSession(id: fresh)
        let broken = try fixture.makeSession(id: corrupted, createdAt: 1_700_000_100)
        try Data("{broken".utf8).write(to: broken.appending(path: "processing_metadata.json"))

        guard case .transcriptUnavailable(_, let freshState, _) = try error(["transcript", fresh.uuidString, "--root", fixture.root.path]),
              case .transcriptUnavailable(_, let corruptedState, let detail) = try error(["transcript", corrupted.uuidString, "--root", fixture.root.path])
        else {
            Issue.record("expected both transcripts to be refused")
            return
        }
        #expect(freshState == "not_processed")
        #expect(corruptedState == "corrupted")
        #expect(detail != nil)
    }

    @Test
    func anIncompleteLastLineIsAnErrorNotAGuess() async throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }
        let id = UUID()
        let session = try await fixture.makeProcessedSession(id: id, texts: ["完了"], state: .complete)
        let log = session.appending(path: "events.jsonl")
        var bytes = try Data(contentsOf: log)
        bytes.append(Data(#"{"event_seq":9999,"event_type":"asr.comp"#.utf8))
        try bytes.write(to: log)
        let before = try StoreSnapshot(fixture.root)

        let listed = try sessions(fixture.root)
        let refusal = try error(["transcript", id.uuidString, "--root", fixture.root.path])

        #expect(listed.first?["state"] as? String == "corrupted")
        #expect(listed.first?["has_transcript"] as? Bool == false)
        guard case .transcriptUnavailable(_, "corrupted", let detail) = refusal else {
            Issue.record("expected a corrupted refusal, got \(refusal)")
            return
        }
        #expect(detail?.isEmpty == false)
        #expect(try StoreSnapshot(fixture.root) == before)
    }

    @Test
    func readsStayConsistentWhileTheLogIsBeingAppended() async throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }
        let id = UUID()
        let session = try fixture.makeSession(id: id)
        let writer = try SessionWriter(sessionURL: session)
        let segments = try await startGeneration(writer: writer, sessionID: id, segmentCount: 60)
        let root = fixture.root

        let done = CompletionFlag()
        let appending = Task {
            defer { Task { await done.set() } }
            for (index, segment) in segments.enumerated() {
                try await appendSegmentAndText(writer: writer, sessionID: id, segment: segment, text: "発話\(index)")
            }
        }
        var reads = 0
        repeat {
            let entry = try #require(sessions(root).first)
            // A read that raced an append is either a consistent running session or a clear error state.
            let state = try #require(entry["state"] as? String)
            #expect(state == "running" || (state == "corrupted" && entry["detail"] is String))
            reads += 1
            await Task.yield()
        } while await !done.value
        try await appending.value

        let final = try #require(sessions(root).first)
        #expect(final["state"] as? String == "running")
        #expect(final["has_transcript"] as? Bool == true)
        #expect(reads >= 1)
    }

    @Test
    func theStoreIsLeftByteForByteUnchanged() async throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }
        let complete = UUID()
        try await fixture.makeProcessedSession(id: complete, createdAt: 1_700_000_300, texts: ["完了"], state: .complete)
        try await fixture.makeProcessedSession(createdAt: 1_700_000_200, texts: ["処理中"], state: nil)
        try fixture.makeSession(createdAt: 1_700_000_100)
        let before = try StoreSnapshot(fixture.root)

        _ = try ReadSessionsCommand.run(arguments: ["sessions", "--root", fixture.root.path])
        _ = try ReadSessionsCommand.run(arguments: ["transcript", complete.uuidString, "--root", fixture.root.path])
        _ = try? ReadSessionsCommand.run(arguments: ["transcript", UUID().uuidString, "--root", fixture.root.path])

        #expect(try StoreSnapshot(fixture.root) == before)
    }

    #if !os(Windows)
    @Test
    func readingNeverWaitsForTheWritersLock() async throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }
        let id = UUID()
        let session = try await fixture.makeProcessedSession(id: id, texts: ["完了"], state: .complete)
        let held = try FileHandle(forUpdating: session.appending(path: "events.jsonl"))
        defer { try? held.close() }
        #expect(flock(held.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        let root = fixture.root
        let finished = LockedBox(false)
        let outcome = LockedBox<Data?>(nil)
        DispatchQueue.global().async {
            outcome.value = try? ReadSessionsCommand.run(arguments: ["transcript", id.uuidString, "--root", root.path])
            finished.value = true
        }

        // A reader that took the lock would block until the writer let go.
        for _ in 0..<200 where !finished.value { try await Task.sleep(for: .milliseconds(50)) }
        #expect(finished.value)
        _ = flock(held.fileDescriptor, LOCK_UN)
        #expect(outcome.value != nil)
    }
    #endif

    @Test
    func aMissingRootIsAnErrorAndIsNotCreated() throws {
        let missing = FileManager.default.temporaryDirectory.appending(path: "no-such-root-\(UUID().uuidString)")

        let refusal = try error(["sessions", "--root", missing.path])

        #expect(refusal == .rootMissing(missing.path))
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test
    func aRootThatIsAFileIsAnError() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "root-file-\(UUID().uuidString)")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(throws: (any Error).self) {
            try ReadSessionsCommand.run(arguments: ["sessions", "--root", file.path])
        }
    }

    @Test
    func anUnknownSessionIDIsAnError() throws {
        let fixture = try ReadSessionsFixture()
        defer { fixture.remove() }
        try fixture.makeSession()
        let unknown = UUID()

        do {
            _ = try ReadSessionsCommand.run(arguments: ["transcript", unknown.uuidString, "--root", fixture.root.path])
            Issue.record("an unknown session must fail")
        } catch let error as SessionDirectoryLookupError {
            #expect(error == .notFound(unknown))
        }
    }

    @Test(arguments: [
        [],
        ["bogus"],
        ["sessions", "extra"],
        ["sessions", "--root"],
        ["sessions", "--root", "a", "--root", "b"],
        ["sessions", "--unknown"],
        ["transcript"],
        ["transcript", "not-a-uuid"],
        ["transcript", "00000000-0000-0000-0000-000000000000", "extra"]
    ])
    func invalidArgumentsAreUsageErrors(arguments: [String]) throws {
        let failure = try error(arguments)

        guard case .usage = failure else {
            Issue.record("expected a usage error, got \(failure)")
            return
        }
        #expect(failure.exitCode == 2)
    }
}

private actor CompletionFlag {
    private(set) var value = false
    func set() { value = true }
}

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
