import Foundation
import Testing
import MacAmbientJevCore
@testable import MacAmbientJevEngineHost
import MacAmbientJevEngineProtocol
import MacAmbientJevTestSupport

@MainActor
@Suite(.timeLimit(.minutes(10)))
struct EngineApplicationExportBusyTests {
    @Test func exportWhileRecordingReturnsBusyWithInspectReason() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ApplicationHarness(root: root)
        harness.start()
        try await harness.hello()
        try await harness.replaceSettings(try engineTestSettings(decisions: false), expectedRevision: nil)
        await harness.awaitModels()

        guard case let .recordingStart(started) = try await harness.call(
            "recording.start",
            payload: "{\"source\":\"microphone\",\"device\":{\"kind\":\"default\"}}"
        ) else {
            Issue.record("recording.start did not return a session")
            return
        }
        let sessionID = try #require(UUID(uuidString: started.sessionID))
        let folder = try SessionDirectoryLocator(fileManager: .default).resolve(
            sessionsRoot: harness.paths.sessionsRoot,
            sessionID: sessionID
        )

        // Inspect while recording is active: export_disabled_reason is busy ("このセッションは処理中のため書き出せません").
        let inspectPayload = String(decoding: try JSONEncoder().encode(
            EngineSessionInspectPayload(folderID: folder.lastPathComponent)
        ), as: UTF8.self)
        guard case let .sessionInspect(summary) = try await harness.call("session.inspect", payload: inspectPayload) else {
            Issue.record("session.inspect did not return a summary")
            return
        }

        let destination = root.appending(path: "export-dest", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let exportPayload = String(decoding: try JSONEncoder().encode(
            try EngineExportPayload(sessionID: started.sessionID, destinationPath: destination.path)
        ), as: UTF8.self)

        var failure: EngineFailure?
        do {
            _ = try await harness.call("session.export", payload: exportPayload)
            Issue.record("session.export must fail while recording")
        } catch let error as CommandFailure {
            failure = error.failure
        }


        #expect(summary.exportDisabledReason == "このセッションは処理中のため書き出せません")
        #expect(failure?.code == .busy)
        #expect(failure?.message == summary.exportDisabledReason)
        #expect(failure?.recoveryAction == .retry)

        try await harness.call("recording.stop", payload: "{\"session_id\":\"\(started.sessionID)\"}")
        _ = try await harness.waitForSession(status: .complete)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }
}
