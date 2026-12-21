import Foundation
import Testing
import MacAmbientJevCore
@testable import MacAmbientJevEngineHost
import MacAmbientJevEngineProtocol
import MacAmbientJevPipeline
import MacAmbientJevTestSupport

@MainActor
@Suite(.timeLimit(.minutes(10)))
struct EngineApplicationExportAdmissionTests {
    private func recordAndComplete(_ harness: ApplicationHarness) async throws -> (id: String, uuid: Foundation.UUID, folder: URL) {
        guard case let .recordingStart(started) = try await harness.call(
            "recording.start", payload: "{\"source\":\"microphone\",\"device\":{\"kind\":\"default\"}}"
        ) else {
            throw NSError(domain: "EngineApplicationExportAdmissionTests", code: 1)
        }
        let capture = try #require(harness.capture.session)
        try await capture.appendSpeech(seconds: 2)
        try await harness.call("recording.stop", payload: "{\"session_id\":\"\(started.sessionID)\"}")
        _ = try await harness.waitForSession(status: .complete)
        let parsedID = Foundation.UUID(uuidString: started.sessionID)
        let uuid = try #require(parsedID)
        let folder = try SessionDirectoryLocator(fileManager: .default).resolve(
            sessionsRoot: harness.paths.sessionsRoot, sessionID: uuid
        )
        return (started.sessionID, uuid, folder)
    }

    #if !os(Windows)
    @Test func regularFileWithTrailingSeparatorIsNotADirectory() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ApplicationHarness(root: root)
        harness.start()
        try await harness.hello()
        try await harness.replaceSettings(try engineTestSettings(decisions: false), expectedRevision: nil)
        await harness.awaitModels()
        let recorded = try await recordAndComplete(harness)
        let session = try await harness.app.core.readableSession(recorded.uuid)
        let regularFile = root.appending(path: "regular-file")
        try Data("not a dir".utf8).write(to: regularFile)
        let trailingSlashPath = regularFile.path + "/"

        let thrown = #expect(throws: NSError.self) {
            try SessionExporter().export(session: session, to: ExportDestinationPath.resolve(trailingSlashPath))
        }
        let error = try #require(thrown)
        #expect(error.domain == NSPOSIXErrorDomain)
        #expect(error.code == Int(ENOTDIR))
        #expect(try await harness.shutdown() == .shutdownRequested)
    }
    #endif

    #if !os(Windows)
    @Test func exportRejectsALinkAddedAfterResolvingDestination() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ApplicationHarness(root: root)
        harness.start()
        try await harness.hello()
        let configured = root.appending(path: "configured-export", directoryHint: .isDirectory)
        let otherDirectory = root.appending(path: "other-directory", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: otherDirectory, withIntermediateDirectories: true)
        try await harness.replaceSettings(try engineTestSettings(decisions: false, exportPath: configured.path), expectedRevision: nil)
        await harness.awaitModels()
        let recorded = try await recordAndComplete(harness)
        await harness.sessionBundleExportGate.arm()
        let payload = String(decoding: try JSONEncoder().encode(
            try EngineExportPayload(sessionID: recorded.id, destinationPath: configured.path)
        ), as: UTF8.self)
        let exportTask = Task { try await harness.call("session.export", payload: payload) }
        await harness.sessionBundleExportGate.waitUntilSuspended()
        try FileManager.default.createSymbolicLink(at: configured, withDestinationURL: otherDirectory)
        await harness.sessionBundleExportGate.release()

        let thrown = await #expect(throws: CommandFailure.self) { try await exportTask.value }
        if let error = thrown { #expect(error.failure.code == .exportFailure) }
        #expect(try FileManager.default.contentsOfDirectory(at: otherDirectory, includingPropertiesForKeys: []).isEmpty)
        if case .exported? = harness.app.core.savedSessionOperations.exports[recorded.uuid] {
            Issue.record("Failed export must not cache a published bundle")
        }
        #expect(try await harness.shutdown() == .shutdownRequested)
    }
    #endif

    @Test func exportRefusesShutdownDuringSessionLookup() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ApplicationHarness(root: root)
        harness.start()
        try await harness.hello()
        let destination = root.appending(path: "export-dest", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try await harness.replaceSettings(try engineTestSettings(decisions: false, exportPath: destination.path), expectedRevision: nil)
        await harness.awaitModels()
        let recorded = try await recordAndComplete(harness)
        harness.app.core.savedSessionsAreStale = true
        harness.app.core.savedSessionsVersion += 1
        await harness.sessionCatalogLookupGate.arm()
        let payload = String(decoding: try JSONEncoder().encode(
            try EngineExportPayload(sessionID: recorded.id, destinationPath: destination.path)
        ), as: UTF8.self)
        let exportTask = Task { try await harness.call("session.export", payload: payload) }
        await harness.sessionCatalogLookupGate.waitUntilSuspended()
        let shutdownTask = Task { try await harness.shutdown() }
        while !harness.app.core.isShuttingDown { await Task.yield() }
        await harness.sessionCatalogLookupGate.release()

        let thrown = await #expect(throws: CommandFailure.self) { try await exportTask.value }
        if let error = thrown {
            #expect(error.failure.code == .cancelled)
            #expect(error.failure.stage == .shutdown)
            #expect(error.failure.message == "終了処理中のため変更を開始できません")
        }
        #expect(try FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: []).isEmpty)
        #expect(try await shutdownTask.value == .shutdownRequested)
    }
}
