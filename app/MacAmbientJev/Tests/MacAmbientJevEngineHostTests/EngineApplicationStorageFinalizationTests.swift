import Foundation
import Testing
import MacAmbientJevCore
@testable import MacAmbientJevEngineHost
import MacAmbientJevEngineProtocol
@testable import MacAmbientJevPipeline
import MacAmbientJevTestSupport

@MainActor
@Suite(.timeLimit(.minutes(10))) struct EngineApplicationStorageFinalizationTests {
#if os(macOS)
    @Test func failedPCMCompactionDoesNotOfferAnExportThatMustFail() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let harness = ApplicationHarness(root: root)
        harness.start()
        try await harness.hello()
        try await harness.replaceSettings(try engineTestSettings(decisions: false), expectedRevision: nil)
        await harness.awaitModels()

        guard case let .recordingStart(started) = try await harness.call(
            "recording.start", payload: "{\"source\":\"microphone\",\"device\":{\"kind\":\"default\"}}"
        ) else {
            Issue.record("recording.start did not return a session")
            return
        }
        let sessionID = try #require(UUID(uuidString: started.sessionID))
        let sessionURL = try SessionDirectoryLocator(fileManager: .default).resolve(
            sessionsRoot: harness.paths.sessionsRoot, sessionID: sessionID
        )
        let layout = SessionLayout(sessionURL: sessionURL)
        let capture = try #require(harness.capture.session)
        try await capture.appendSpeech(seconds: 2)

        // The capture writer writes inside audio/processing. Prevent the later FLAC publication at audio/.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: layout.audioDirectory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: layout.audioDirectory.path) }
        try await harness.call("recording.stop", payload: "{\"session_id\":\"\(started.sessionID)\"}")
        await harness.app.core.processingCoordinator.waitUntilIdle()

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: layout.audioDirectory.path)
        let manifest = try layout.loadManifest()
        #expect(try ProcessingMetadataStore(sessionURL: sessionURL).load()?.state == .complete)
        guard case .recordedPCM? = try layout.audioSource(for: manifest) else {
            Issue.record("a failed FLAC compaction must retain authoritative PCM")
            return
        }
        #expect(try SessionStorageMaintenance.required(layout: layout, manifest: manifest) == .compactRecording)

        guard case let .sessionList(page) = try await harness.call(
            "session.list", payload: "{\"cursor\":null,\"limit\":100}"
        ) else {
            Issue.record("session.list did not return a page")
            return
        }
        let summary = try #require(page.sessions.first { $0.folderID == sessionURL.lastPathComponent })
        let expected = "録音の FLAC 化が終わっていないため書き出せません"
        #expect(summary.status == .finalized)
        #expect(summary.statusText.contains(expected))
        #expect(!summary.canExport)

        let destination = root.appending(path: "pcm-export", directoryHint: .isDirectory)
        let payload = try EngineExportPayload(sessionID: started.sessionID, destinationPath: destination.path)
        let payloadJSON = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        do {
            _ = try await harness.call("session.export", payload: payloadJSON)
            Issue.record("export must not be actionable before recording compaction completes")
        } catch let error as CommandFailure {
            #expect(error.failure.code == .exportFailure)
            #expect(error.failure.message == expected)
        }

        #expect(try await harness.shutdown() == .shutdownRequested)
    }
#endif
}
