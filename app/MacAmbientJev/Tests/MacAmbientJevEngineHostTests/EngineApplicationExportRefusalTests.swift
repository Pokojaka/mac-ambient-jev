import Foundation
import Testing
import MacAmbientJevCore
@testable import MacAmbientJevEngineHost
import MacAmbientJevEngineProtocol
import MacAmbientJevPipeline
import MacAmbientJevTestSupport
#if os(Windows)
import WinSDK
#endif

@MainActor
@Suite(.timeLimit(.minutes(10)))
struct EngineApplicationExportRefusalTests {
    private func recordAndComplete(_ harness: ApplicationHarness) async throws -> (id: String, uuid: Foundation.UUID, folder: URL) {
        guard case let .recordingStart(started) = try await harness.call(
            "recording.start",
            payload: "{\"source\":\"microphone\",\"device\":{\"kind\":\"default\"}}"
        ) else {
            throw NSError(domain: "Repro", code: 1, userInfo: [NSLocalizedDescriptionKey: "recording.start failed"])
        }
        let capture = try #require(harness.capture.session)
        try await capture.appendSpeech(seconds: 2)
        try await harness.call("recording.stop", payload: "{\"session_id\":\"\(started.sessionID)\"}")
        _ = try await harness.waitForSession(status: .complete)
        let parsedID = Foundation.UUID(uuidString: started.sessionID)
        let uuid = try #require(parsedID)
        let folder = try SessionDirectoryLocator(fileManager: .default).resolve(
            sessionsRoot: harness.paths.sessionsRoot,
            sessionID: uuid
        )
        return (started.sessionID, uuid, folder)
    }

    /// 保存整理中でも、整理が終わっても書き出せないセッションは busy でなくその理由で拒否し、busy の拒否は保存しない。
    @Test func maintenanceRefusesACorruptedRecordingWithItsExportReasonNotBusy() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ApplicationHarness(root: root)
        harness.start()
        try await harness.hello()
        let configured = root.appending(path: "configured-export", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: configured, withIntermediateDirectories: true)
        try await harness.replaceSettings(
            try engineTestSettings(decisions: false, exportPath: configured.path),
            expectedRevision: nil
        )
        await harness.awaitModels()
        let recorded = try await recordAndComplete(harness)
        let core = harness.app.core
        let baseSession = try await core.readableSession(recorded.uuid)

        // Corrupted (not exportable even after maintenance) PCM session
        let corruptedPCM = SavedSession(
            sessionID: recorded.uuid,
            sessionURL: recorded.folder,
            createdAt: baseSession.createdAt,
            source: baseSession.source,
            duration: baseSession.duration,
            audio: .available(.recordedPCM(AudioCheckpoint(
                committedFrames: 32_000, sampleRate: 16_000, channelCount: 1, sampleFormat: .float32LE,
                chunkFiles: ["chunk-000000.f32le"], chunkFrameCounts: [32_000], gapEvents: []
            ))),
            hasTranscriptRows: false,
            processingStatus: .corrupted("events.jsonl corrupted")
        )
        core.savedSessionOperations.replaceSessions([.readable(corruptedPCM)])
        core.savedSessionsAreStale = false
        core.processingCoordinator.beginStorageMaintenance()

        let summary = try core.sessionSummary(.readable(corruptedPCM))
        #expect(summary.exportDisabledReason == "文字起こしデータが破損しているため書き出せません")

        let exportPayload = String(decoding: try JSONEncoder().encode(
            try EngineExportPayload(sessionID: recorded.id, destinationPath: configured.path)
        ), as: UTF8.self)
        var failure: EngineFailure?
        do {
            _ = try await harness.call("session.export", payload: exportPayload)
            Issue.record("session.export must fail for corrupted PCM session")
        } catch let error as CommandFailure {
            failure = error.failure
        }

        #expect(failure?.code == .exportFailure)
        #expect(failure?.message == "文字起こしデータが破損しているため書き出せません")
        #expect(core.savedSessionOperations.exports[recorded.uuid] == nil)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    /// 整理が終われば書き出せる PCM 録音は保存整理中 busy で拒否され、その拒否は設定済み書き出し先でも保存しない。
    @Test func maintenanceRefusesAnExportableRecordingAsBusyWithoutStoringIt() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ApplicationHarness(root: root)
        harness.start()
        try await harness.hello()
        let configured = root.appending(path: "configured-export", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: configured, withIntermediateDirectories: true)
        try await harness.replaceSettings(
            try engineTestSettings(decisions: false, exportPath: configured.path),
            expectedRevision: nil
        )
        await harness.awaitModels()
        let recorded = try await recordAndComplete(harness)
        let core = harness.app.core
        let base = try await core.readableSession(recorded.uuid)
        let pcm = SavedSession(
            sessionID: recorded.uuid, sessionURL: recorded.folder, createdAt: base.createdAt,
            source: base.source, duration: base.duration,
            audio: .available(.recordedPCM(AudioCheckpoint(
                committedFrames: 32_000, sampleRate: 16_000, channelCount: 1, sampleFormat: .float32LE,
                chunkFiles: ["chunk-000000.f32le"], chunkFrameCounts: [32_000], gapEvents: []
            ))),
            hasTranscriptRows: true, processingStatus: .complete
        )
        core.savedSessionOperations.replaceSessions([.readable(pcm)])
        core.savedSessionsAreStale = false
        core.processingCoordinator.beginStorageMaintenance()

        let exportPayload = String(decoding: try JSONEncoder().encode(
            try EngineExportPayload(sessionID: recorded.id, destinationPath: configured.path)
        ), as: UTF8.self)
        do {
            _ = try await harness.call("session.export", payload: exportPayload)
            Issue.record("session.export must be refused during storage maintenance")
        } catch let error as CommandFailure {
            #expect(error.failure.code == .busy)
        }
        #expect(core.savedSessionOperations.exports[recorded.uuid] == nil)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    /// 末尾に区切りのある通常ファイルは、session.inspect と同じくディレクトリでないエラー（POSIX は ENOTDIR、Windows は ERROR_DIRECTORY）で拒否する。
    @Test func exportToARegularFileWithTrailingSlashFailsWithNotADirectory() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ApplicationHarness(root: root)
        harness.start()
        try await harness.hello()
        let regularFile = root.appending(path: "regular-file")
        try Data("not a dir".utf8).write(to: regularFile)
        let trailingSlashPath = regularFile.path + "/"

        let thrown = #expect(throws: NSError.self) {
            try ExportDestinationPath.resolve(trailingSlashPath)
        }
        let directError = try #require(thrown)
        #if os(Windows)
        #expect(directError.domain == "NSWin32ErrorDomain")
        #expect(directError.code == Int(ERROR_DIRECTORY))
        #else
        #expect(directError.domain == NSPOSIXErrorDomain)
        #expect(directError.code == Int(ENOTDIR))
        #endif

        try await harness.replaceSettings(
            try engineTestSettings(decisions: false, exportPath: trailingSlashPath),
            expectedRevision: nil
        )
        await harness.awaitModels()
        let recorded = try await recordAndComplete(harness)

        let inspectPayload = String(decoding: try JSONEncoder().encode(
            EngineSessionInspectPayload(folderID: recorded.folder.lastPathComponent)
        ), as: UTF8.self)
        guard case let .sessionInspect(summary) = try await harness.call("session.inspect", payload: inspectPayload) else {
            Issue.record("session.inspect failed")
            return
        }
        #expect(summary.error != nil)

        let exportPayload = String(decoding: try JSONEncoder().encode(
            try EngineExportPayload(sessionID: recorded.id, destinationPath: trailingSlashPath)
        ), as: UTF8.self)
        var exportFailure: EngineFailure?
        do {
            _ = try await harness.call("session.export", payload: exportPayload)
            Issue.record("session.export must fail for regular-file/")
        } catch let error as CommandFailure {
            exportFailure = error.failure
        }
        let failure = try #require(exportFailure)
        #expect(failure.code == .exportFailure)
        #expect(failure.message == directError.localizedDescription)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }
}
