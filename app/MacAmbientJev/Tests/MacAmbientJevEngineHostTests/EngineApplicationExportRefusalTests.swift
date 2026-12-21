import Foundation
import Testing
import MacAmbientJevCore
@testable import MacAmbientJevEngineHost
import MacAmbientJevEngineProtocol
import MacAmbientJevPipeline
import MacAmbientJevTestSupport

@MainActor
@Suite(.timeLimit(.minutes(10)))
struct EngineApplicationExportRefusalTests {
    private func recordAndComplete(_ harness: ApplicationHarness) async throws -> (id: String, uuid: UUID, folder: URL) {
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
        let uuid = try #require(UUID(uuidString: started.sessionID))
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

    /// 書き出しの途中で PCM から FLAC への圧縮が終わったとき、検証は古い状態でなく mutation 内で読んだ状態で行う。
    @Test func exportUsesTheSessionAsOfTheMutationNotTheOneBeforeIt() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ApplicationHarness(root: root)
        harness.start()
        try await harness.hello()
        try await harness.replaceSettings(try engineTestSettings(decisions: false), expectedRevision: nil)
        await harness.awaitModels()
        let recorded = try await recordAndComplete(harness)
        let core = harness.app.core
        let realFLACSession = try await core.readableSession(recorded.uuid)

        // Start with stale PCM snapshot in catalog cache (no disk lookup needed)
        let stalePCM = SavedSession(
            sessionID: recorded.uuid,
            sessionURL: recorded.folder,
            createdAt: realFLACSession.createdAt,
            source: realFLACSession.source,
            duration: realFLACSession.duration,
            audio: .available(.recordedPCM(AudioCheckpoint(
                committedFrames: 32_000, sampleRate: 16_000, channelCount: 1, sampleFormat: .float32LE,
                chunkFiles: ["chunk-000000.f32le"], chunkFrameCounts: [32_000], gapEvents: []
            ))),
            hasTranscriptRows: true,
            processingStatus: .complete
        )
        core.savedSessionOperations.replaceSessions([.readable(stalePCM)])
        core.savedSessionsAreStale = false

        let destination = root.appending(path: "export-dest", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let payload = try EngineExportPayload(sessionID: recorded.id, destinationPath: destination.path)
        let context = EngineRequestContext(requestID: try EngineID(999), events: EngineEventEmitter(transport: harness.transport))

        // The export starts while the catalog still holds the PCM snapshot; the compaction lands before the
        // mutation body runs.
        let exportTask = Task { @MainActor in
            try await core.export(payload, context: context)
        }
        // `performMutation` registers its task before the mutation body starts, so a pending mutation is the
        // point after any read that happens outside of it.
        var yields = 0
        while core.mutationTasks.isEmpty {
            yields += 1
            try #require(yields < 1_000, "the export never reached performMutation")
            await Task.yield()
        }
        core.savedSessionOperations.replaceSessions([.readable(realFLACSession)])
        core.savedSessionsAreStale = false

        let result = try await exportTask.value
        #expect(URL(fileURLWithPath: result.destinationPath).lastPathComponent == recorded.folder.lastPathComponent)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    /// 末尾に区切りのある通常ファイルは、session.inspect と同じく ENOTDIR で拒否する。
    @Test func exportToARegularFileWithTrailingSlashFailsWithNotADirectory() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ApplicationHarness(root: root)
        harness.start()
        try await harness.hello()
        let regularFile = root.appending(path: "regular-file")
        try Data("not a dir".utf8).write(to: regularFile)
        let trailingSlashPath = regularFile.path + "/"

        // Direct ExportDestinationPath.resolve rejects "<file>/" with ENOTDIR
        let directError = #expect(throws: NSError.self) {
            try ExportDestinationPath.resolve(trailingSlashPath)
        }
        #expect(directError?.domain == NSPOSIXErrorDomain)
        #expect(directError?.code == Int(ENOTDIR))

        // Configure exportDestinationPath to "<file>/"
        try await harness.replaceSettings(
            try engineTestSettings(decisions: false, exportPath: trailingSlashPath),
            expectedRevision: nil
        )
        await harness.awaitModels()
        let recorded = try await recordAndComplete(harness)

        // session.inspect resolves the raw String -> ENOTDIR ("Not a directory")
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
        #expect(failure.message.contains(String(cString: strerror(ENOTDIR))))
        #expect(try await harness.shutdown() == .shutdownRequested)
    }
}
