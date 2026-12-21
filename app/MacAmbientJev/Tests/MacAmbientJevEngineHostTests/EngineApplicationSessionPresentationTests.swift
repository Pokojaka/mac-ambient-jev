import Foundation
import Testing
import MacAmbientJevCore
@testable import MacAmbientJevEngineHost
import MacAmbientJevEngineProtocol
@testable import MacAmbientJevPipeline
import MacAmbientJevTestSupport

private actor PresentationDecisionProvider: DecisionProvider {
    func assessBoundaries(_ request: ClauseBoundaryRequest) async throws -> ClauseBoundaryResponse {
        ClauseBoundaryResponse(
            probabilities: Dictionary(uniqueKeysWithValues: request.candidates.map { ($0.id, 0.9) }),
            continuationProbability: request.next.map { _ in 0.1 },
            fillerRanges: [],
            inputTokens: 1
        )
    }

    func classifyPriorities(_ targets: [PriorityTextTarget]) async throws -> PriorityBatchResponse {
        var decisions: [String: ContentPriorityDecision] = [:]
        for target in targets {
            decisions[target.key] = try ContentPriorityDecision(
                priority: .primary,
                confidence: 0.95,
                probabilities: ["PRIMARY": 0.975, "LOW_PRIORITY": 0.025]
            )
        }
        return PriorityBatchResponse(decisions: decisions, inputTokens: 1)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(10))) struct EngineApplicationSessionPresentationTests {
    @Test func sessionDisplayNameUsesTheExplicitTimeZoneAndJapaneseLocale() {
        let date = Date(timeIntervalSince1970: 1_741_429_351)
        let japanTimeZone = TimeZone(secondsFromGMT: 9 * 3600)!
        let utcTimeZone = TimeZone(secondsFromGMT: 0)!

        #expect(EngineApplicationCore.sessionDisplayName(date, timeZone: japanTimeZone) == "2025年3月8日 19:22")
        #expect(EngineApplicationCore.sessionDisplayName(date, timeZone: utcTimeZone) == "2025年3月8日 10:22")
    }

    private func prepared(_ root: URL, decisions: Bool) async throws -> ApplicationHarness {
        let harness = ApplicationHarness(root: root)
        harness.start()
        try await harness.hello()
        try await harness.replaceSettings(try engineTestSettings(decisions: decisions), expectedRevision: nil)
        await harness.awaitModels()
        return harness
    }

    private func requestContext(for harness: ApplicationHarness) throws -> EngineRequestContext {
        EngineRequestContext(requestID: try EngineID(1), events: EngineEventEmitter(transport: harness.transport))
    }

    private func recordAndProcess(in harness: ApplicationHarness) async throws -> (id: String, folder: URL) {
        guard case let .recordingStart(started) = try await harness.call(
            "recording.start", payload: "{\"source\":\"microphone\",\"device\":{\"kind\":\"default\"}}"
        ) else {
            Issue.record("recording.start did not return a session")
            throw TestTimeout(description: "missing recording session")
        }
        let capture = try #require(harness.capture.session)
        try await capture.appendSpeech(seconds: 2)
        try await harness.call("recording.stop", payload: "{\"session_id\":\"\(started.sessionID)\"}")
        let processed = try await harness.waitForSession(status: .complete)
        #expect(processed.sessionID == started.sessionID)
        await harness.app.core.processingCoordinator.waitUntilIdle()
        let sessionID = try #require(UUID(uuidString: started.sessionID))
        let folder = try SessionDirectoryLocator(fileManager: .default).resolve(
            sessionsRoot: harness.paths.sessionsRoot, sessionID: sessionID
        )
        return (started.sessionID, folder)
    }

    @Test func explicitExportSucceedsWhenConfiguredDestinationCannotResolve() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        let loop = root.appending(path: "loop", directoryHint: .isDirectory)
        #if os(Windows)
        let loopPath = loop.path.replacingOccurrences(of: "/", with: "\\")
        #else
        let loopPath = loop.path
        #endif
        try FileManager.default.createSymbolicLink(atPath: loopPath, withDestinationPath: loopPath)
        try await harness.replaceSettings(try engineTestSettings(exportPath: loopPath), expectedRevision: 1)

        let destination = root.appending(path: "valid-export", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let payload = try EngineExportPayload(sessionID: recorded.id, destinationPath: destination.path)
        let json = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        guard case let .sessionExport(exported) = try await harness.call("session.export", payload: json) else {
            Issue.record("session.export did not return a result")
            return
        }
        let bundle = URL(fileURLWithPath: exported.destinationPath, isDirectory: true)
        #expect(bundle.deletingLastPathComponent().path == (try ExportDestinationPath.resolve(destination.path)).url.path)
        #expect(FileManager.default.fileExists(atPath: bundle.path))
        #expect(harness.app.core.savedSessionOperations.exports[try #require(UUID(uuidString: recorded.id))] == nil)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    private func createSession(
        in harness: ApplicationHarness,
        source: SessionSource,
        createdAt: Date,
        includeImportedOriginal: Bool
    ) throws -> URL {
        let folder = try SessionBootstrapper(fileManager: .default).createSession(
            paths: harness.paths,
            sessionID: UUID(),
            source: source,
            createdAt: createdAt,
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        _ = try SessionWriter(sessionURL: folder)
        if includeImportedOriginal, case .imported = source {
            let audio = SessionLayout(sessionURL: folder).audioDirectory
            try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
            try Data([0x52, 0x49, 0x46, 0x46, 0x01, 0x02, 0x03]).write(to: audio.appending(path: "original.wav"))
        }
        return folder
    }

    private func inspect(_ harness: ApplicationHarness, folderID: String) async throws -> EngineSessionSummary {
        let payload = try EngineSessionInspectPayload(folderID: folderID)
        let json = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        guard case let .sessionInspect(summary) = try await harness.call("session.inspect", payload: json) else {
            Issue.record("session.inspect did not return a summary")
            throw TestTimeout(description: "missing session.inspect result")
        }
        return summary
    }

    private func list(
        _ core: EngineApplicationCore,
        context: EngineRequestContext,
        cursor: String?,
        limit: Int
    ) async throws -> EngineSessionListResult {
        try await core.list(EngineSessionListPayload(cursor: cursor, limit: limit), context: context)
    }

    private func listedSession(_ harness: ApplicationHarness, sessionID: String) async throws -> EngineSessionSummary {
        guard case let .sessionList(page) = try await harness.call(
            "session.list", payload: "{\"cursor\":null,\"limit\":100}"
        ) else {
            throw TestTimeout(description: "session.list did not return a page")
        }
        return try #require(page.sessions.first { $0.sessionID == sessionID })
    }

    private func expectRecordingWithoutPublishedAudio(_ summary: EngineSessionSummary) {
        #expect(summary.status == .recording)
        #expect(summary.statusText == "保存済み音声がありません")
        #expect(summary.reprocessDisabledReason != nil)
        #expect(summary.retryDecisionsDisabledReason != nil)
        #expect(summary.exportDisabledReason != nil)
        guard case let .readable(_, source, audio, hasTranscript) = summary.metadata else {
            Issue.record("live recording metadata should be readable")
            return
        }
        #expect(source == .microphone)
        #expect(audio == .missing)
        #expect(!hasTranscript)
    }

    private func inspect(
        _ core: EngineApplicationCore,
        context: EngineRequestContext,
        folderID: String
    ) async throws -> EngineSessionSummary {
        try await core.inspect(EngineSessionInspectPayload(folderID: folderID), context: context)
    }

    private func saveStatus(
        at sessionURL: URL, state: ProcessingMetadata.State, reason: String? = nil
    ) async throws {
        let layout = SessionLayout(sessionURL: sessionURL)
        let sessionID = try layout.loadManifest().sessionID
        let writer = try SessionWriter(sessionURL: sessionURL)
        let stateFromLog = try ProcessingLogState(eventsURL: layout.eventsURL, sessionID: sessionID)
        let generation: PipelineGeneration
        if let stateFromLog {
            generation = stateFromLog.generation
        } else {
            let provenance = RunProvenance(
                engine: "host-test-presentation", model: nil, version: "1", configuration: [:]
            )
            generation = PipelineGeneration(
                id: UUID(), runs: ActiveRuns(segmentation: "presentation-seg", asr: "presentation-asr"),
                sampleRate: CanonicalAudio.sampleRate,
                segmentationProvenance: provenance, asrProvenance: provenance
            )
            try await writer.append(generation.startEvent(sessionID: sessionID))
        }
        try ProcessingMetadataStore(sessionURL: sessionURL).save(ProcessingMetadata(
            generationID: generation.id, state: state, failureReason: reason
        ))
    }

    private func completeDecisionProcessing(at sessionURL: URL, sessionID: UUID) async throws {
        let layout = SessionLayout(sessionURL: sessionURL)
        let stored = try #require(try EventLogTranscriptReader().read(eventsURL: layout.eventsURL, sessionID: sessionID))
        let activeRuns = stored.state.runs
        let usage = DecisionUsageCounter()
        let identity = try DecisionModelIdentity(
            backend: "host-test", model: "deterministic-test", modelRevision: String(repeating: "0", count: 64)
        )
        let decisions = DecisionCoordinator(
            provider: PresentationDecisionProvider(), identity: identity, usageCounter: usage
        )
        let boundaryRunID = "presentation-boundary"
        let priorityRunID = "presentation-priority"
        let writer = try SessionWriter(sessionURL: sessionURL)
        let source = try StoredTranscriptSource(
            state: stored.state, boundaryRunID: boundaryRunID, priorityRunID: priorityRunID
        )
        let session = try await LiveContentPrioritySession.openReplacement(
            sessionID: sessionID, writer: writer, source: source,
            plan: ReplacementPlan(
                boundaryRunID: boundaryRunID, priorityRunID: priorityRunID,
                boundaryTargets: Set(stored.pendingDecisions.boundarySegments),
                clauseTargets: Set(stored.pendingDecisions.clauses),
                carry: ReplacementCarry(events: stored.events, runs: activeRuns),
                keepsBoundaryRun: false
            ),
            makeDecisions: { decisions }, usageCounter: usage, onStatus: { _ in }, onUpdate: { _ in }
        )
        try await session.replace(snapshot: await source.snapshot())
        let previous: DecisionRunIDs?
        if let boundary = activeRuns.clauseBoundary, let priority = activeRuns.contentPriority {
            previous = DecisionRunIDs(boundary: boundary, priority: priority)
        } else {
            previous = nil
        }
        try await writer.append(DecisionRunReplacement(
            generationID: stored.state.generation.id, previous: previous,
            replacement: DecisionRunIDs(boundary: boundaryRunID, priority: priorityRunID)
        ).selectionEvent(sessionID: sessionID))
    }

    @Test func recordingPresentationMatchesInspectAndTracksExportState() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        let sessionID = try #require(UUID(uuidString: recorded.id))
        try await completeDecisionProcessing(at: recorded.folder, sessionID: sessionID)
        let manifest = try SessionLayout(sessionURL: recorded.folder).loadManifest()
        let resolved = try SessionDirectoryLocator(fileManager: .default).resolve(
            sessionsRoot: harness.paths.sessionsRoot, sessionID: sessionID
        )
        #expect(resolved.standardizedFileURL.path == recorded.folder.standardizedFileURL.path)

        guard case let .sessionList(initialList) = try await harness.call(
            "session.list", payload: "{\"cursor\":null,\"limit\":100}"
        ) else {
            Issue.record("session.list did not return a page")
            return
        }
        let listed = try #require(initialList.sessions.first { $0.folderID == recorded.folder.lastPathComponent })
        let inspected = try await inspect(harness, folderID: listed.folderID)
        #expect(listed == inspected)
        #expect(listed.sessionID == recorded.id)
        #expect(listed.folderPath == resolved.path)
        #expect(listed.displayName == EngineApplicationCore.sessionDisplayName(
            manifest.createdAt, timeZone: harness.app.core.timeZone
        ))
        #expect(listed.statusText == "文字起こしあり")
        #expect(listed.reprocessDisabledReason == nil)
        #expect(listed.retryDecisionsDisabledReason == "判定が無効のため再試行できません")
        #expect(listed.exportDisabledReason == nil)
        #expect(listed.status == .complete)
        #expect(listed.metadata == .readable(
            createdAt: manifest.createdAt.timeIntervalSince1970,
            source: .microphone,
            audio: .available,
            hasTranscript: true
        ))

        let destination = root.appending(path: "explicit-export", directoryHint: .isDirectory)
        try await harness.replaceSettings(try engineTestSettings(exportPath: destination.path), expectedRevision: 1)
        let exportPayload = try EngineExportPayload(sessionID: recorded.id, destinationPath: destination.path)
        let exportJSON = String(decoding: try JSONEncoder().encode(exportPayload), as: UTF8.self)
        guard case let .sessionExport(exported) = try await harness.call("session.export", payload: exportJSON) else {
            Issue.record("session.export did not return a result")
            return
        }
        let bundle = URL(fileURLWithPath: exported.destinationPath, isDirectory: true)
        let expectedBundle = try ExportDestinationPath.resolve(destination.path).url.appending(path: recorded.folder.lastPathComponent)
        #expect(bundle.standardizedFileURL.path == expectedBundle.standardizedFileURL.path)
        #expect(FileManager.default.fileExists(atPath: bundle.appending(path: "transcript.txt").path))
        #expect(FileManager.default.fileExists(atPath: bundle.appending(path: "audio.flac").path))

        let afterExport = try await inspect(harness, folderID: listed.folderID)
        #expect(afterExport.exportPath == exported.destinationPath)
        guard case let .sessionList(freshList) = try await harness.call(
            "session.list", payload: "{\"cursor\":null,\"limit\":100}"
        ) else {
            Issue.record("fresh session.list did not return a page")
            return
        }
        let freshListed = try #require(freshList.sessions.first { $0.folderID == listed.folderID })
        #expect(freshListed == afterExport)

        let probedExisting = try await inspect(harness, folderID: listed.folderID)
        #expect(probedExisting.exportPath == exported.destinationPath)
        #expect(harness.app.core.savedSessionOperations.exports[sessionID] == .exported(
            SessionExportResult(folder: bundle, warning: nil)
        ))

        let currentTranscript = try Data(contentsOf: bundle.appending(path: "transcript.txt"))
        try Data("an older version".utf8).write(to: bundle.appending(path: "transcript.txt"))
        harness.app.core.savedSessionOperations.resetExportDestination()
        let staleProbe = try await inspect(harness, folderID: listed.folderID)
        #expect(staleProbe.exportPath == nil, "An export whose transcript is not the current one is not reported as exported.")
        #expect(try String(contentsOf: bundle.appending(path: "transcript.txt"), encoding: .utf8) == "an older version")
        try currentTranscript.write(to: bundle.appending(path: "transcript.txt"))

        try FileManager.default.removeItem(at: bundle.appending(path: "audio.flac"))
        harness.app.core.savedSessionOperations.resetExportDestination()
        let incompleteProbe = try await inspect(harness, folderID: listed.folderID)
        #expect(incompleteProbe.exportPath == nil)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func reexportCompletesWithAWarningWhenThePreviousBundleCannotBeRemoved() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appending(path: "reexport", directoryHint: .isDirectory)
        let exporter = SessionExporter(operations: SessionExporter.DirectoryOperations(
            remove: { url, root in
                if url.lastPathComponent.hasSuffix(".previous") { throw PreviousBundleRemovalRefused() }
                try SessionExporter.DirectoryOperations.live.remove(url, root)
            },
            rename: SessionExporter.DirectoryOperations.live.rename
        ))
        let harness = ApplicationHarness(root: root, sessionExporter: exporter)
        harness.start()
        try await harness.hello()
        try await harness.replaceSettings(try engineTestSettings(exportPath: destination.path), expectedRevision: nil)
        await harness.awaitModels()
        let recorded = try await recordAndProcess(in: harness)
        let exportPayload = try EngineExportPayload(sessionID: recorded.id, destinationPath: destination.path)
        let exportJSON = String(decoding: try JSONEncoder().encode(exportPayload), as: UTF8.self)
        guard case let .sessionExport(first) = try await harness.call("session.export", payload: exportJSON) else {
            Issue.record("first session.export did not return a result")
            return
        }
        guard case let .sessionExport(second) = try await harness.call("session.export", payload: exportJSON) else {
            Issue.record("re-export did not return a result")
            return
        }
        #expect(second.destinationPath == first.destinationPath)
        let inspected = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(inspected.exportPath == second.destinationPath)
        #expect(inspected.exportWarning?.contains("書き出しは完了しましたが") == true)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func recordingListPublishesAudioAfterTheFirstDurableChunk() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        var activeSessionID: String?

        do {
            guard case let .recordingStart(started) = try await harness.call(
                "recording.start", payload: "{\"source\":\"microphone\",\"device\":{\"kind\":\"default\"}}"
            ) else {
                throw TestTimeout(description: "recording.start did not return a session")
            }
            activeSessionID = started.sessionID
            let capture = try #require(harness.capture.session)

            let initialCheckpoint = try await capture.committedCheckpoint()
            #expect(initialCheckpoint.committedFrames == 0)
            let beforeCaptureAudio = try await listedSession(harness, sessionID: started.sessionID)
            expectRecordingWithoutPublishedAudio(beforeCaptureAudio)

            // A 0.25-second partial chunk remains in memory and is not a source audio file.
            try await capture.appendSpeech(seconds: 0.25)
            let partialCheckpoint = try await capture.committedCheckpoint()
            #expect(partialCheckpoint.committedFrames == 0)
            let duringPartialChunk = try await listedSession(harness, sessionID: started.sessionID)
            expectRecordingWithoutPublishedAudio(duringPartialChunk)

            // 0.75 more seconds crosses the writer's 0.5-second chunk boundary.
            try await capture.appendSpeech(seconds: 0.75)
            let committedCheckpoint = try await capture.committedCheckpoint()
            #expect(committedCheckpoint.committedFrames > 0)
            #expect(!capture.isStopped)

            let duringCommittedCapture = try await listedSession(harness, sessionID: started.sessionID)
            #expect(duringCommittedCapture.status == .recording)
            #expect(duringCommittedCapture.statusText == "処理中")
            #expect(duringCommittedCapture.reprocessDisabledReason != nil)
            #expect(duringCommittedCapture.retryDecisionsDisabledReason != nil)
            #expect(duringCommittedCapture.exportDisabledReason != nil)
            guard case let .readable(_, source, audio, hasTranscript) = duringCommittedCapture.metadata else {
                Issue.record("live recording metadata should be readable")
                throw TestTimeout(description: "live recording metadata was unreadable")
            }
            #expect(source == .microphone)
            #expect(audio == .available)
            #expect(!hasTranscript)

            try await harness.call("recording.stop", payload: "{\"session_id\":\"\(started.sessionID)\"}")
            #expect(capture.isStopped)

            let afterStop = try await listedSession(harness, sessionID: started.sessionID)
            #expect(afterStop.status != .recording)
            guard case let .readable(_, _, audio, _) = afterStop.metadata else {
                Issue.record("saved recording metadata should be readable")
                throw TestTimeout(description: "saved recording metadata was unreadable")
            }
            #expect(audio == .available)
        } catch {
            if let activeSessionID, let capture = harness.capture.session, !capture.isStopped {
                _ = try? await harness.call(
                    "recording.stop", payload: "{\"session_id\":\"\(activeSessionID)\"}"
                )
            }
            if let capture = harness.capture.session, !capture.isStopped {
                _ = try? await capture.stop()
            }
            _ = try? await harness.shutdown()
            throw error
        }
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func exportProbeFailuresAreReportedOnSummariesWithoutCachingOrFailingListOrInspect() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        let sessionID = try #require(UUID(uuidString: recorded.id))
        let other = try createSession(
            in: harness, source: .recording(.microphone), createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            includeImportedOriginal: false
        )
        let invalidDestination = root.appending(path: "export-destination-file")
        try Data([0x01]).write(to: invalidDestination)
        try await harness.replaceSettings(
            try engineTestSettings(exportPath: invalidDestination.path), expectedRevision: 1
        )

        guard case let .sessionList(listedPage) = try await harness.call(
            "session.list", payload: "{\"cursor\":null,\"limit\":100}"
        ) else {
            Issue.record("session.list should succeed when export destination probing fails")
            return
        }
        let listed = try #require(listedPage.sessions.first { $0.folderID == recorded.folder.lastPathComponent })
        let unrelated = try #require(listedPage.sessions.first { $0.folderID == other.lastPathComponent })
        #expect(harness.app.core.savedSessionOperations.exports[sessionID] == nil)
        let message = try #require(listed.error?.message)
        #expect(message.hasPrefix("書き出し先を確認できません: "))
        #expect(listed.error?.code == .exportFailure)
        #expect(listed.error?.message == message)
        #expect(listed.error?.stage == .exporting)
        #expect(listed.error?.sessionID == EngineFailures.wireID(sessionID))
        #expect(listed.error?.requestID == nil)
        #expect(listed.error?.severity == .error)
        #expect(listed.error?.recoveryAction == .retry)
        #expect(listed.exportPath == nil)
        #expect(listed.status == .complete)
        #expect(listed.statusText == "文字起こしあり・判定を再試行")
        #expect(listed.metadata == .readable(
            createdAt: try SessionLayout(sessionURL: recorded.folder).loadManifest().createdAt.timeIntervalSince1970,
            source: .microphone, audio: .available, hasTranscript: true
        ))
        #expect(unrelated.error == nil)
        #expect(unrelated.exportPath == nil)

        let inspected = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(inspected.error == listed.error)
        #expect(inspected.exportPath == nil)

        #if !os(Windows)
        let symlinkDestination = root.appending(path: "symlink-export-destination", directoryHint: .isDirectory)
        let symlinkTarget = root.appending(path: "symlink-export-target", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: symlinkDestination, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: symlinkTarget, withIntermediateDirectories: true)
        let symlinkChild = symlinkDestination.appending(
            path: recorded.folder.lastPathComponent, directoryHint: .isDirectory
        )
        try FileManager.default.createSymbolicLink(at: symlinkChild, withDestinationURL: symlinkTarget)
        try await harness.replaceSettings(
            try engineTestSettings(exportPath: symlinkDestination.path), expectedRevision: 2
        )
        guard case let .sessionList(symlinkPage) = try await harness.call(
            "session.list", payload: "{\"cursor\":null,\"limit\":100}"
        ) else {
            Issue.record("session.list should also succeed when a probed export child is a symlink")
            return
        }
        let symlinkListed = try #require(
            symlinkPage.sessions.first { $0.folderID == recorded.folder.lastPathComponent }
        )
        #expect(harness.app.core.savedSessionOperations.exports[sessionID] == nil)
        let symlinkMessage = try #require(symlinkListed.error?.message)
        #expect(symlinkMessage.hasPrefix("書き出し先を確認できません: "))
        #expect(symlinkListed.error?.code == .exportFailure)
        #expect(symlinkListed.error?.message == symlinkMessage)
        #expect(symlinkListed.exportPath == nil)
        #expect(try await inspect(harness, folderID: recorded.folder.lastPathComponent) == symlinkListed)
        #endif
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func exportDestinationRecoveryClearsAnEarlierProbeFailure() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        let sessionID = try #require(UUID(uuidString: recorded.id))
        let destination = root.appending(path: "exports", directoryHint: .isDirectory)
        try await harness.replaceSettings(try engineTestSettings(exportPath: destination.path), expectedRevision: 1)
        let exportPayload = try EngineExportPayload(sessionID: recorded.id, destinationPath: destination.path)
        let exportJSON = String(decoding: try JSONEncoder().encode(exportPayload), as: UTF8.self)
        guard case let .sessionExport(exported) = try await harness.call("session.export", payload: exportJSON) else {
            Issue.record("session.export did not return a result")
            return
        }

        // The destination becomes unreadable: a file stands where the folder was.
        let away = root.appending(path: "exports-away", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: destination, to: away)
        try Data([0x01]).write(to: destination)
        harness.app.core.savedSessionOperations.resetExportDestination()
        let during = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(during.error?.code == .exportFailure)
        #expect(during.exportPath == nil)
        #expect(harness.app.core.savedSessionOperations.exports[sessionID] == nil)

        // The destination comes back; the next inspect and list probe it again.
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: away, to: destination)
        let afterInspect = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(afterInspect.error == nil)
        #expect(afterInspect.exportPath == exported.destinationPath)
        #expect(try await listedSession(harness, sessionID: recorded.id) == afterInspect)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func reprocessForgetsTheCachedExportSoItIsProbedAgainstTheNewTranscript() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        let destination = root.appending(path: "exports", directoryHint: .isDirectory)
        try await harness.replaceSettings(try engineTestSettings(exportPath: destination.path), expectedRevision: 1)
        let exportPayload = try EngineExportPayload(sessionID: recorded.id, destinationPath: destination.path)
        let exportJSON = String(decoding: try JSONEncoder().encode(exportPayload), as: UTF8.self)
        guard case let .sessionExport(exported) = try await harness.call("session.export", payload: exportJSON) else {
            Issue.record("session.export did not return a result")
            return
        }
        let before = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(before.exportPath == exported.destinationPath)

        let sessionID = try #require(UUID(uuidString: recorded.id))
        let prepareGate = harness.inference.prepareGate
        await prepareGate.arm()
        defer { Task { await prepareGate.release() } }
        try await harness.replaceSettings(try EngineSettings(
            schemaVersion: 1, source: .microphone, device: .default, threads: 2, lowHeat: false,
            decisionsEnabled: false, automaticExport: false, exportDestinationPath: destination.path
        ), expectedRevision: 2)
        await prepareGate.waitUntilSuspended()
        let reprocess = Task {
            try await harness.call("session.reprocess", payload: "{\"session_id\":\"\(recorded.id)\"}")
        }
        do {
            try await harness.sink.changes.wait("reprocess held for model preparation") {
                harness.app.core.processingQueue.modelHeld.contains { $0.sessionID == sessionID }
            }
            let during = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
            #expect(during.exportPath == nil)
            #expect(harness.app.core.savedSessionOperations.exports[sessionID] == nil)

            try Data("an older version".utf8).write(
                to: URL(fileURLWithPath: exported.destinationPath, isDirectory: true).appending(path: "transcript.txt")
            )
        } catch {
            await prepareGate.release()
            _ = await reprocess.result
            _ = try? await harness.shutdown()
            throw error
        }
        await prepareGate.release()
        _ = try await reprocess.value
        await harness.app.core.processingCoordinator.waitUntilIdle()

        let after = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(after.exportPath == nil)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func decisionRetryRejectsWhenModelPreparationFailed() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let h = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: h)

        let failure = EngineAdapterError(
            code: .modelMissing, message: "判定用モデルを準備できません", recoveryAction: .prepareModels, details: []
        )
        h.inference.failPrepare(with: failure)
        try await h.replaceSettings(
            try EngineSettings(
                schemaVersion: 1, source: .microphone, device: .default,
                threads: 2, lowHeat: false, decisionsEnabled: true, automaticExport: false, exportDestinationPath: nil
            ),
            expectedRevision: 1
        )
        await h.awaitModels()
        let inspected = try await inspect(h, folderID: recorded.folder.lastPathComponent)
        #expect(inspected.retryDecisionsDisabledReason == "モデルの準備に失敗しました。「設定」の「モデルを準備」で再試行してください。")

        do {
            _ = try await h.call("session.retry_decisions", payload: "{\"session_id\":\"\(recorded.id)\"}")
            Issue.record("session.retry_decisions must be refused after model preparation failed")
        } catch let error as CommandFailure {
            #expect(error.failure.code == .modelMissing)
            #expect(error.failure.message == failure.message)
            #expect(error.failure.recoveryAction == .prepareModels)
        }
        #expect(!h.app.core.processingQueue.containsProcessing(try #require(UUID(uuidString: recorded.id))))
        #expect(try await h.shutdown() == .shutdownRequested)
    }

    @Test func oldExportCompletionDoesNotRestoreThePreviousDestination() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        let sessionID = try #require(UUID(uuidString: recorded.id))
        let destinationA = root.appending(path: "export-A", directoryHint: .isDirectory)
        let destinationB = root.appending(path: "export-B", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destinationB, withIntermediateDirectories: false)
        try await harness.replaceSettings(
            try engineTestSettings(decisions: true, exportPath: destinationA.path), expectedRevision: 1
        )

        let gate = harness.sessionBundleExportGate
        let core = harness.app.core
        let context = try requestContext(for: harness)
        let payload = try EngineExportPayload(sessionID: recorded.id, destinationPath: destinationA.path)
        await gate.arm()
        defer { Task { await gate.release() } }
        let export = Task { try await core.export(payload, context: context) }
        await gate.waitUntilSuspended()
        try await harness.replaceSettings(
            try engineTestSettings(decisions: true, exportPath: destinationB.path), expectedRevision: 2
        )
        let summary = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        let reprocessReason = "このセッションは書き出し中のため再処理できません"
        let exportReason = "このセッションは書き出し中です"
        #expect(summary.reprocessDisabledReason == reprocessReason)
        #expect(summary.retryDecisionsDisabledReason == reprocessReason)
        #expect(summary.exportDisabledReason == exportReason)

        let sessionPayload = "{\"session_id\":\"\(recorded.id)\"}"
        let manualExport = try EngineExportPayload(sessionID: recorded.id, destinationPath: destinationB.path)
        let exportPayload = String(decoding: try JSONEncoder().encode(manualExport), as: UTF8.self)
        let actions = [
            ("session.reprocess", sessionPayload, reprocessReason),
            ("session.retry_decisions", sessionPayload, reprocessReason),
            ("session.export", exportPayload, exportReason)
        ]
        for (command, commandPayload, expectedReason) in actions {
            var failure: EngineFailure?
            do {
                _ = try await harness.call(command, payload: commandPayload)
                Issue.record("\(command) must be refused while its export is held")
            } catch let error as CommandFailure {
                failure = error.failure
            }
            #expect(failure?.code == .busy)
            #expect(failure?.message == expectedReason)
        }

        await gate.release()
        let result = try await export.value
        let oldBundle = try ExportDestinationPath.resolve(destinationA.path).url.appending(path: recorded.folder.lastPathComponent)
        #expect(result.destinationPath == oldBundle.path)
        #expect(FileManager.default.fileExists(atPath: oldBundle.appending(path: "transcript.txt").path))

        let after = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(after.exportPath == nil, "The empty current destination B must not report the bundle in A.")
        #expect(core.savedSessionOperations.exports[sessionID] == nil)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func autoExportAcrossReadableSessionFollowsADestinationChange() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let destinationA = root.appending(path: "export-A", directoryHint: .isDirectory)
        let destinationB = root.appending(path: "export-B", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destinationB, withIntermediateDirectories: true)
        let recorded = try await recordAndProcess(in: harness)
        try await harness.replaceSettings(
            try engineTestSettings(automaticExport: true, exportPath: destinationA.path), expectedRevision: 1
        )
        _ = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(!harness.app.core.savedSessionsAreStale)

        let gate = harness.sessionCatalogLookupGate
        await gate.arm()
        defer { Task { await gate.release() } }
        let reprocess = Task {
            try await harness.call("session.reprocess", payload: "{\"session_id\":\"\(recorded.id)\"}")
        }
        await gate.waitUntilSuspended()
        _ = try await reprocess.value
        try await harness.replaceSettings(
            try engineTestSettings(automaticExport: false, exportPath: destinationB.path), expectedRevision: 2
        )
        await gate.release()
        await harness.app.core.processingCoordinator.waitUntilIdle()

        let after = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        let oldBundle = destinationA.appending(path: recorded.folder.lastPathComponent)
        #expect(!FileManager.default.fileExists(atPath: oldBundle.appending(path: "transcript.txt").path))
        #expect(after.exportPath == nil)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func manualExportAcrossReadableSessionDoesNotCacheAChangedDestination() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let destinationA = root.appending(path: "export-A", directoryHint: .isDirectory)
        let destinationB = root.appending(path: "export-B", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destinationB, withIntermediateDirectories: true)
        try await harness.replaceSettings(try engineTestSettings(exportPath: destinationA.path), expectedRevision: 1)
        let recorded = try await recordAndProcess(in: harness)

        harness.app.core.savedSessionsAreStale = true
        let gate = harness.sessionCatalogLookupGate
        await gate.arm()
        defer { Task { await gate.release() } }
        let payload = try EngineExportPayload(sessionID: recorded.id, destinationPath: destinationA.path)
        let json = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        let export = Task { try await harness.call("session.export", payload: json) }
        await gate.waitUntilSuspended()
        try await harness.replaceSettings(try engineTestSettings(exportPath: destinationB.path), expectedRevision: 2)
        await gate.release()
        _ = try await export.value

        let after = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(after.exportPath == nil, "The empty current destination B must not report the bundle in A.")
        #expect(harness.app.core.savedSessionOperations.exports[try #require(UUID(uuidString: recorded.id))] == nil)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func queuedAutoExportReportsExportingInsteadOfAStaleExportFailure() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let first = try await recordAndProcess(in: harness)
        let second = try await recordAndProcess(in: harness)
        let destination = root.appending(path: "queued-exports", directoryHint: .isDirectory)
        try await harness.replaceSettings(
            try engineTestSettings(automaticExport: true, exportPath: destination.path), expectedRevision: 1
        )

        let gate = harness.sessionBundleExportGate
        await gate.arm()
        defer { Task { await gate.release() } }
        _ = try await harness.call("session.reprocess", payload: "{\"session_id\":\"\(first.id)\"}")
        await gate.waitUntilSuspended()
        _ = try await harness.call("session.reprocess", payload: "{\"session_id\":\"\(second.id)\"}")
        let secondID = try #require(UUID(uuidString: second.id))
        #expect(harness.app.core.processingCoordinator.isAutoExporting(sessionID: secondID))
        harness.app.core.savedSessionOperations.recordExistingExport(.failed("stale failure"), sessionID: secondID)

        let summary = try await inspect(harness, folderID: second.folder.lastPathComponent)
        #expect(summary.exportDisabledReason == "このセッションは書き出し中です")
        #expect(summary.error == nil)
        #expect(summary.exportPath == nil)

        await gate.release()
        await harness.app.core.processingCoordinator.waitUntilIdle()
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func queuedAutoExportRejectsManualExport() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let first = try await recordAndProcess(in: harness)
        let second = try await recordAndProcess(in: harness)
        let destination = root.appending(path: "queued-exports", directoryHint: .isDirectory)
        try await harness.replaceSettings(
            try engineTestSettings(automaticExport: true, exportPath: destination.path), expectedRevision: 1
        )

        let gate = harness.sessionBundleExportGate
        await gate.arm()
        defer { Task { await gate.release() } }
        _ = try await harness.call("session.reprocess", payload: "{\"session_id\":\"\(first.id)\"}")
        await gate.waitUntilSuspended()
        _ = try await harness.call("session.reprocess", payload: "{\"session_id\":\"\(second.id)\"}")

        let secondID = try #require(UUID(uuidString: second.id))
        #expect(harness.app.core.processingCoordinator.isAutoExporting(sessionID: secondID))
        let summary = try await inspect(harness, folderID: second.folder.lastPathComponent)
        let reason = "このセッションは書き出し中です"
        #expect(summary.exportDisabledReason == reason)
        let manualPayload = try EngineExportPayload(sessionID: second.id, destinationPath: destination.path)
        let manualJSON = String(decoding: try JSONEncoder().encode(manualPayload), as: UTF8.self)
        var manualFailure: EngineFailure?
        do {
            _ = try await harness.call("session.export", payload: manualJSON)
            Issue.record("manual export must be refused while automatic export is queued")
        } catch let error as CommandFailure {
            manualFailure = error.failure
        }
        #expect(manualFailure?.code == .busy)
        #expect(manualFailure?.message == reason)

        await gate.release()
        await harness.app.core.processingCoordinator.waitUntilIdle()
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test(arguments: [ProcessingMetadata.State.paused, .failed])
    func sessionsThatCannotExportSkipTheDestinationProbe(state: ProcessingMetadata.State) async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        try await saveStatus(at: recorded.folder, state: state, reason: state == .failed ? "ASR failed" : nil)
        let invalidDestination = root.appending(path: "export-destination-file")
        try Data([0x01]).write(to: invalidDestination)
        try await harness.replaceSettings(
            try engineTestSettings(exportPath: invalidDestination.path), expectedRevision: 1
        )

        let summary = try await inspect(harness, folderID: recorded.folder.lastPathComponent)

        #expect(summary.exportDisabledReason == "処理が完了していないため書き出せません")
        #expect(summary.error == nil)
        #expect(summary.exportPath == nil)

        let destination = root.appending(path: "explicit-export", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let payload = try EngineExportPayload(sessionID: recorded.id, destinationPath: destination.path)
        let json = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        var failure: EngineFailure?
        do {
            _ = try await harness.call("session.export", payload: json)
            Issue.record("session.export must be refused for an incomplete session")
        } catch let error as CommandFailure {
            failure = error.failure
        }
        #expect(failure?.code == .exportFailure)
        #expect(failure?.message == summary.exportDisabledReason)
        #expect(!FileManager.default.fileExists(atPath: destination.appending(path: recorded.folder.lastPathComponent).path))
        #expect(harness.app.core.savedSessionOperations.exports[try #require(UUID(uuidString: recorded.id))] == nil)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func corruptedTranscriptSkipsTheDestinationProbe() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        try Data("{not-json}\n".utf8).write(to: SessionLayout(sessionURL: recorded.folder).eventsURL)
        let invalidDestination = root.appending(path: "export-destination-file")
        try Data([0x01]).write(to: invalidDestination)
        try await harness.replaceSettings(
            try engineTestSettings(exportPath: invalidDestination.path), expectedRevision: 1
        )

        let summary = try await inspect(harness, folderID: recorded.folder.lastPathComponent)

        #expect(summary.exportDisabledReason == "文字起こしデータが破損しているため書き出せません")
        #expect(summary.error == nil)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

#if !os(Windows)
    @Test func destinationIdentityAppliesDotDotAfterExpandingASymlink() throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let realParent = root.appending(path: "real", directoryHint: .isDirectory)
        let realSub = realParent.appending(path: "sub", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: realSub, withIntermediateDirectories: true)
        let link = root.appending(path: "link", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realSub)

        let viaLink = link.path + "/../missing"
        #expect(try ExportDestinationIdentity.isSame(viaLink, realParent.appending(path: "missing").path))
        #expect(try !ExportDestinationIdentity.isSame(viaLink, root.appending(path: "missing").path))
    }

    @Test func destinationIdentityExpandsADanglingSymlink() throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let realParent = root.appending(path: "real", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: realParent, withIntermediateDirectories: true)
        let realTarget = realParent.appending(path: "dest", directoryHint: .isDirectory)
        let link = root.appending(path: "dest-link", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realTarget)

        #expect(try ExportDestinationIdentity.isSame(link.path, realTarget.path))
        #expect(try ExportDestinationIdentity.isSame(link.path + "/nested", realTarget.path + "/nested"))
    }

    @Test func exportThroughDotDotOverASymlinkIsNotCachedForAnUnrelatedConfiguredDestination() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let realParent = root.appending(path: "real", directoryHint: .isDirectory)
        let realSub = realParent.appending(path: "sub", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: realSub, withIntermediateDirectories: true)
        let link = root.appending(path: "link", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realSub)
        let unrelated = root.appending(path: "missing", directoryHint: .isDirectory)
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        let sessionID = try #require(UUID(uuidString: recorded.id))
        try await harness.replaceSettings(try engineTestSettings(exportPath: unrelated.path), expectedRevision: 1)

        let payload = try EngineExportPayload(sessionID: recorded.id, destinationPath: link.path + "/../missing")
        _ = try await harness.call("session.export", payload: String(decoding: try JSONEncoder().encode(payload), as: UTF8.self))

        let folderName = recorded.folder.lastPathComponent
        #expect(FileManager.default.fileExists(atPath: realParent.appending(path: "missing/\(folderName)").path))
        #expect(!FileManager.default.fileExists(atPath: unrelated.appending(path: folderName).path))
        #expect(harness.app.core.savedSessionOperations.exports[sessionID] == nil)
        #expect(try await inspect(harness, folderID: folderName).exportPath == nil)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func summaryProbesTheDestinationTheExporterWritesTo() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let realParent = root.appending(path: "real", directoryHint: .isDirectory)
        let realSub = realParent.appending(path: "sub", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: realSub, withIntermediateDirectories: true)
        let link = root.appending(path: "link", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realSub)
        let configured = link.path + "/../missing"
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        try await harness.replaceSettings(try engineTestSettings(exportPath: configured), expectedRevision: 1)
        let payload = try EngineExportPayload(sessionID: recorded.id, destinationPath: configured)
        _ = try await harness.call("session.export", payload: String(decoding: try JSONEncoder().encode(payload), as: UTF8.self))
        harness.app.core.savedSessionOperations.resetExportDestination()

        let summary = try await inspect(harness, folderID: recorded.folder.lastPathComponent)

        let exportPath = try #require(summary.exportPath)
        #expect(URL(fileURLWithPath: exportPath).deletingLastPathComponent().resolvingSymlinksInPath().path
            == realParent.appending(path: "missing").resolvingSymlinksInPath().path)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }
    #endif

    #if os(Windows)
    @Test func destinationIdentityMatchesExtendedDriveAndJunctionSpellings() throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appending(path: "destination", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let path = destination.withUnsafeFileSystemRepresentation { String(cString: $0!) }
        #expect(path.count > 2 && path.dropFirst(1).first == ":")
        #expect(try ExportDestinationIdentity.isSame(path, "\\\\?\\" + path))
        #expect(try ExportDestinationIdentity.isSame(path, "\\??\\" + path))

        let junction = root.appending(path: "junction", directoryHint: .isDirectory)
        let nativeJunction = junction.withUnsafeFileSystemRepresentation { String(cString: $0!) }
        let systemRoot = try #require(ProcessInfo.processInfo.environment["SystemRoot"])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: systemRoot).appending(path: "System32/cmd.exe")
        process.arguments = ["/d", "/c", "mklink", "/J", nativeJunction, path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "\(text)")
        #expect(try ExportDestinationIdentity.isSame(path, nativeJunction))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_AMBIENT_JEV_TEST_UNC_EXPORT_DIRECTORY"] != nil))
    func destinationIdentityMatchesExtendedUNCSpelling() throws {
        let path = try #require(ProcessInfo.processInfo.environment["MAC_AMBIENT_JEV_TEST_UNC_EXPORT_DIRECTORY"])
        try #require(path.hasPrefix("\\\\"))
        _ = try FileManager.default.contentsOfDirectory(atPath: path)
        let extended = "\\\\?\\UNC\\" + String(path.dropFirst(2))
        #expect(try ExportDestinationIdentity.isSame(path, extended))
    }
    #endif

    @Test func settingsDestinationChangesInvalidateCachedExportProbes() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        let sessionID = try #require(UUID(uuidString: recorded.id))
        let core = harness.app.core

        let invalidDestination = root.appending(path: "export-destination-file")
        try Data([0x01]).write(to: invalidDestination)
        try await harness.replaceSettings(
            try engineTestSettings(exportPath: invalidDestination.path), expectedRevision: 1
        )
        let failedProbe = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(failedProbe.error?.code == .exportFailure)
        #expect(failedProbe.exportPath == nil)
        #expect(core.savedSessionOperations.exports[sessionID] == nil, "A failed probe is reported, not cached.")
        let failureMessage = try #require(failedProbe.error?.message)

        do {
            try await harness.replaceSettings(
                try engineTestSettings(automaticExport: true, exportPath: invalidDestination.path), expectedRevision: 1
            )
            Issue.record("a stale settings revision should fail")
        } catch let error as CommandFailure {
            #expect(error.failure.code == .staleRevision)
        }
        #expect(core.savedSessionOperations.exports[sessionID] == nil)

        try await harness.replaceSettings(
            try engineTestSettings(automaticExport: true, exportPath: invalidDestination.path), expectedRevision: 2
        )
        #expect(core.savedSessionOperations.exports[sessionID] == nil)
        let unchangedDestinationProbe = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(unchangedDestinationProbe.error?.message == failureMessage)
        #expect(unchangedDestinationProbe.exportPath == nil)

        let completeDestination = root.appending(path: "complete-export", directoryHint: .isDirectory)
        let session = try await core.readableSession(sessionID)
        let completeBundle = try SessionExporter().export(
            session: session, to: ExportDestinationPath.resolve(completeDestination.path)
        )
        #expect(FileManager.default.fileExists(atPath: completeBundle.folder.appending(path: "transcript.txt").path))
        #expect(FileManager.default.fileExists(atPath: completeBundle.folder.appending(path: "audio.flac").path))

        try await harness.replaceSettings(
            try engineTestSettings(exportPath: completeDestination.path), expectedRevision: 3
        )
        #expect(core.savedSessionOperations.exports[sessionID] == nil)
        let completeProbe = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(completeProbe.error == nil)
        #expect(completeProbe.exportPath == completeBundle.folder.path)
        #expect(core.savedSessionOperations.exports[sessionID] == .exported(completeBundle))

        let emptyDestination = root.appending(path: "empty-export", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: emptyDestination, withIntermediateDirectories: false)
        try await harness.replaceSettings(
            try engineTestSettings(exportPath: emptyDestination.path), expectedRevision: 4
        )
        #expect(core.savedSessionOperations.exports[sessionID] == nil)
        let emptyProbe = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(emptyProbe.error == nil)
        #expect(emptyProbe.exportPath == nil)
        #expect(core.savedSessionOperations.exports[sessionID] == nil)

        try await harness.replaceSettings(
            try engineTestSettings(exportPath: completeDestination.path), expectedRevision: 5
        )
        #expect(core.savedSessionOperations.exports[sessionID] == nil)
        let reprobedComplete = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(reprobedComplete.error == nil)
        #expect(reprobedComplete.exportPath == completeBundle.folder.path)
        #expect(core.savedSessionOperations.exports[sessionID] == .exported(completeBundle))

        try await harness.replaceSettings(try engineTestSettings(), expectedRevision: 6)
        #expect(core.savedSessionOperations.exports[sessionID] == nil)
        let noDestination = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(noDestination.error == nil)
        #expect(noDestination.exportPath == nil)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func catalogFixturesExposeReadableAndUnreadableMetadataWithoutInventingFields() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let epoch = Date(timeIntervalSince1970: 1_700_100_000)
        let missingRecording = try createSession(
            in: harness, source: .recording(.systemAudio), createdAt: epoch, includeImportedOriginal: false
        )
        let imported = try createSession(
            in: harness, source: .imported(originalFilename: "lecture.wav"), createdAt: epoch.addingTimeInterval(1), includeImportedOriginal: true
        )
        let corruptMetadata = try createSession(
            in: harness, source: .imported(originalFilename: "corrupt.wav"), createdAt: epoch.addingTimeInterval(2), includeImportedOriginal: true
        )
        try Data("{broken".utf8).write(to: SessionLayout(sessionURL: corruptMetadata).processingMetadataURL)
        let missingImportedOriginal = try createSession(
            in: harness, source: .imported(originalFilename: "missing.wav"), createdAt: epoch.addingTimeInterval(3), includeImportedOriginal: false
        )
        let brokenFolder = harness.paths.sessionsRoot.appending(path: "broken-manifest", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: brokenFolder, withIntermediateDirectories: true)
        try Data("{broken".utf8).write(to: SessionLayout(sessionURL: brokenFolder).manifestURL)

        let knownSessionID = UUID()
        let directUnreadable = try harness.app.core.sessionSummary(.unreadable(
            sessionURL: root.appending(path: "direct-unreadable", directoryHint: .isDirectory),
            sessionID: knownSessionID,
            reason: "known manifest identity"
        ))
        #expect(directUnreadable.sessionID == EngineFailures.wireID(knownSessionID))
        #expect(directUnreadable.error?.sessionID == EngineFailures.wireID(knownSessionID))

        let mismatchedOriginal = try createSession(
            in: harness, source: .imported(originalFilename: "mismatched-folder.wav"),
            createdAt: epoch.addingTimeInterval(4), includeImportedOriginal: true
        )
        let mismatchedFolder = harness.paths.sessionsRoot.appending(
            path: "manifest-id-mismatch", directoryHint: .isDirectory
        )
        try FileManager.default.moveItem(at: mismatchedOriginal, to: mismatchedFolder)
        let mismatchedSessionID = try SessionLayout(sessionURL: mismatchedFolder).loadManifest().sessionID

        let missing = try await inspect(harness, folderID: missingRecording.lastPathComponent)
        #expect(missing.statusText == "保存済み音声がありません")
        #expect(missing.metadata == .readable(
            createdAt: epoch.timeIntervalSince1970, source: .systemAudio, audio: .missing, hasTranscript: false
        ))
        #expect(missing.reprocessDisabledReason != nil)
        #expect(missing.exportDisabledReason != nil)

        let retained = try await inspect(harness, folderID: imported.lastPathComponent)
        #expect(retained.metadata == .readable(
            createdAt: epoch.addingTimeInterval(1).timeIntervalSince1970,
            source: .imported(originalFilename: "lecture.wav"), audio: .available, hasTranscript: false
        ))
        #expect(retained.statusText == "未処理")
        #expect(retained.reprocessDisabledReason == nil)

        let corrupted = try await inspect(harness, folderID: corruptMetadata.lastPathComponent)
        #expect(corrupted.statusText == "文字起こしデータが破損しています（音声から再処理できます）")
        #expect(corrupted.reprocessDisabledReason == nil)
        #expect(corrupted.exportDisabledReason != nil)

        let missingOriginal = try await inspect(harness, folderID: missingImportedOriginal.lastPathComponent)
        guard case let .readable(_, _, audio, false) = missingOriginal.metadata,
              case let .unreadable(reason) = audio else {
            Issue.record("missing imported original was not reported as unreadable audio")
            return
        }
        #expect(missingOriginal.statusText == "音声を読めません: \(reason)")
        #expect(missingOriginal.reprocessDisabledReason != nil)
        #expect(missingOriginal.exportDisabledReason != nil)

        let unreadable = try await inspect(harness, folderID: brokenFolder.lastPathComponent)
        #expect(unreadable.status == .unreadable)
        #expect(unreadable.sessionID == nil)
        #expect(unreadable.error?.sessionID == nil)
        #expect(unreadable.displayName == "日時を読み取れません")
        #expect(unreadable.folderID == brokenFolder.lastPathComponent)
        #expect(unreadable.folderPath == brokenFolder.path)
        #expect(unreadable.error != nil)
        #expect(unreadable.metadata == .unreadable(reason: unreadable.error!.message))
        #expect(unreadable.reprocessDisabledReason != nil && unreadable.retryDecisionsDisabledReason != nil && unreadable.exportDisabledReason != nil)

        let knownUnreadable = try await inspect(harness, folderID: mismatchedFolder.lastPathComponent)
        #expect(knownUnreadable.status == .unreadable)
        #expect(knownUnreadable.sessionID == EngineFailures.wireID(mismatchedSessionID))
        #expect(knownUnreadable.error?.sessionID == EngineFailures.wireID(mismatchedSessionID))
        guard case let .unreadable(knownReason) = knownUnreadable.metadata else {
            Issue.record("a manifest identity mismatch should have unreadable metadata")
            return
        }
        #expect(knownUnreadable.error?.message == knownReason)
        #expect(knownUnreadable.reprocessDisabledReason != nil && knownUnreadable.retryDecisionsDisabledReason != nil && knownUnreadable.exportDisabledReason != nil)

        guard case let .sessionList(page) = try await harness.call(
            "session.list", payload: "{\"cursor\":null,\"limit\":100}"
        ) else {
            Issue.record("session.list did not return a page")
            return
        }
        let listedUnreadable = try #require(page.sessions.first { $0.folderID == brokenFolder.lastPathComponent })
        #expect(listedUnreadable.status == unreadable.status)
        #expect(listedUnreadable.folderPath == unreadable.folderPath)
        #expect(listedUnreadable.error?.sessionID == nil)
        let listedKnownUnreadable = try #require(page.sessions.first { $0.folderID == mismatchedFolder.lastPathComponent })
        #expect(listedKnownUnreadable.sessionID == EngineFailures.wireID(mismatchedSessionID))
        #expect(listedKnownUnreadable.error?.sessionID == EngineFailures.wireID(mismatchedSessionID))
        #expect(listedUnreadable.reprocessDisabledReason != nil && listedUnreadable.retryDecisionsDisabledReason != nil && listedUnreadable.exportDisabledReason != nil)
        do {
            _ = try await inspect(harness, folderID: "not-a-session")
            Issue.record("unknown session folder should fail")
        } catch let error as CommandFailure {
            #expect(error.failure.code == .sessionNotFound)
        }
        do {
            _ = try await inspect(harness, folderID: "../outside-catalog")
            Issue.record("traversal-shaped folder ID should fail")
        } catch let error as CommandFailure {
            #expect(error.failure.code == .sessionNotFound)
        }
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func processingWordingAndPendingClassificationFollowRealMetadataAndEvents() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let sessionURL = try createSession(
            in: harness, source: .imported(originalFilename: "state.wav"),
            createdAt: Date(timeIntervalSince1970: 1_700_200_000), includeImportedOriginal: true
        )
        let stateCases: [(ProcessingMetadata.State?, String?, String)] = [
            (nil, nil, "未処理"),
            (.running, nil, "処理中"),
            (.failed, "decode stopped", "再処理が必要: decode stopped"),
            (.paused, nil, "処理は中断されました。次回の起動時に再開できます")
        ]
        for (state, reason, expectedText) in stateCases {
            if let state { try await saveStatus(at: sessionURL, state: state, reason: reason) }
            let summary = try await inspect(
                harness.app.core, context: requestContext(for: harness), folderID: sessionURL.lastPathComponent
            )
            #expect(summary.statusText == expectedText)
        }
        let emptyComplete = try createSession(
            in: harness, source: .imported(originalFilename: "empty-complete.wav"),
            createdAt: Date(timeIntervalSince1970: 1_700_200_001), includeImportedOriginal: true
        )
        let emptyCompleteID = try SessionLayout(sessionURL: emptyComplete).loadManifest().sessionID
        try await writeTranscriptHistory(at: emptyComplete, sessionID: emptyCompleteID, segmentCount: 0)
        let completeSummary = try await inspect(
            harness.app.core, context: requestContext(for: harness), folderID: emptyComplete.lastPathComponent
        )
        #expect(completeSummary.statusText == "処理完了")
        #expect(completeSummary.exportDisabledReason != nil)
        let withRows = try createSession(
            in: harness, source: .imported(originalFilename: "rows-complete.wav"),
            createdAt: Date(timeIntervalSince1970: 1_700_200_002), includeImportedOriginal: true
        )
        let withRowsID = try SessionLayout(sessionURL: withRows).loadManifest().sessionID
        try await writeTranscriptHistory(at: withRows, sessionID: withRowsID, segmentCount: 1)
        let withRowsSummary = try await inspect(
            harness.app.core, context: requestContext(for: harness), folderID: withRows.lastPathComponent
        )
        #expect(withRowsSummary.statusText == "文字起こしあり・判定を再試行")

        let missing = try createSession(
            in: harness, source: .recording(.microphone), createdAt: Date(timeIntervalSince1970: 1_700_200_100), includeImportedOriginal: false
        )
        try await saveStatus(at: missing, state: .failed, reason: "failure hidden by audio")
        let unreadable = try createSession(
            in: harness, source: .imported(originalFilename: "unreadable.wav"), createdAt: Date(timeIntervalSince1970: 1_700_200_101), includeImportedOriginal: false
        )
        try await saveStatus(at: unreadable, state: .failed, reason: "failure hidden by unreadable audio")
        let missingSummary = try await inspect(harness.app.core, context: requestContext(for: harness), folderID: missing.lastPathComponent)
        #expect(missingSummary.statusText == "保存済み音声がありません")
        #expect(missingSummary.exportDisabledReason == missingSummary.statusText)
        let unreadableSummary = try await inspect(harness.app.core, context: requestContext(for: harness), folderID: unreadable.lastPathComponent)
        guard case let .readable(_, _, .unreadable(reason), false) = unreadableSummary.metadata else {
            Issue.record("missing import must be unreadable audio")
            return
        }
        #expect(unreadableSummary.statusText == "音声を読めません: \(reason)")
        #expect(unreadableSummary.exportDisabledReason == unreadableSummary.statusText)

        let recorded = try await recordAndProcess(in: harness)
        let layout = SessionLayout(sessionURL: recorded.folder)
        try await harness.replaceSettings(try engineTestSettings(decisions: true), expectedRevision: 1)
        await harness.awaitModels()
        let pending = try await inspect(harness.app.core, context: requestContext(for: harness), folderID: recorded.folder.lastPathComponent)
        #expect(pending.statusText == "文字起こしあり・判定を再試行")
        #expect(pending.retryDecisionsDisabledReason == nil)
        #expect(pending.reprocessDisabledReason == nil)
        let manifest = try layout.loadManifest()
        #expect(pending.metadata == .readable(
            createdAt: manifest.createdAt.timeIntervalSince1970, source: .microphone,
            audio: .available, hasTranscript: true
        ))

        let recordedAudioURL = layout.recordingFLACURL
        let recordedAudioData = try Data(contentsOf: recordedAudioURL)
        try FileManager.default.removeItem(at: recordedAudioURL)
        var recordedAudioRestored = false
        defer {
            if !recordedAudioRestored {
                try? recordedAudioData.write(to: recordedAudioURL)
            }
        }
        let withoutAudio = try await inspect(
            harness.app.core, context: requestContext(for: harness), folderID: recorded.folder.lastPathComponent
        )
        guard case .readable(_, _, .unreadable(_), true) = withoutAudio.metadata else {
            Issue.record("missing recorded FLAC must preserve the pending transcript and report unreadable audio")
            return
        }
        #expect(withoutAudio.retryDecisionsDisabledReason != nil)
        #expect(withoutAudio.exportDisabledReason == withoutAudio.statusText)

        try recordedAudioData.write(to: recordedAudioURL)
        recordedAudioRestored = true
        #expect(try Data(contentsOf: recordedAudioURL) == recordedAudioData)
        let restoredAudio = try await inspect(
            harness.app.core, context: requestContext(for: harness), folderID: recorded.folder.lastPathComponent
        )
        guard case .readable(_, _, .available, true) = restoredAudio.metadata else {
            Issue.record("restored recorded FLAC must retain the pending transcript")
            return
        }
        #expect(restoredAudio.retryDecisionsDisabledReason == nil)

        try await harness.replaceSettings(try engineTestSettings(decisions: false), expectedRevision: 2)
        let disabled = try await inspect(harness.app.core, context: requestContext(for: harness), folderID: recorded.folder.lastPathComponent)
        #expect(disabled.retryDecisionsDisabledReason == "判定が無効のため再試行できません")
        #expect(disabled.statusText == "文字起こしあり・判定を再試行")
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func actionGatesReflectLiveCoreStateAndDoNotRequireAnExportDestination() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        try await harness.replaceSettings(try engineTestSettings(decisions: true), expectedRevision: 1)
        let core = harness.app.core
        let context = try requestContext(for: harness)
        let sessionID = try #require(UUID(uuidString: recorded.id))
        let readable = try #require(core.savedSessionOperations.readableSession(sessionID))
        let initial = try await inspect(core, context: context, folderID: recorded.folder.lastPathComponent)
        #expect(initial.exportDisabledReason == nil)
        #expect(initial.exportPath == nil)
        #expect(initial.reprocessDisabledReason == nil)
        #expect(initial.retryDecisionsDisabledReason == nil)

        core.recording.beginImport()
        #expect((try await inspect(core, context: context, folderID: recorded.folder.lastPathComponent)).reprocessDisabledReason == "音声ファイルを読み込んでいるため処理を開始できません")
        core.recording.finish()

        core.isPreparingModels = true
        #expect((try await inspect(core, context: context, folderID: recorded.folder.lastPathComponent)).reprocessDisabledReason == nil)
        core.isPreparingModels = false

        core.processingCoordinator.beginStorageMaintenance()
        #expect((try await inspect(core, context: context, folderID: recorded.folder.lastPathComponent)).reprocessDisabledReason == "起動時の保存データの整理が終わるまで処理を開始できません")
        await core.processingCoordinator.recoverPendingSessions(
            effects: core,
            scan: { SessionRecoveryScan(candidates: [], maintenance: [], failures: []) },
            maintain: { _, _ in [:] }
        )

        let installedInference = try #require(core.inference)
        core.inference = nil
        #expect((try await inspect(core, context: context, folderID: recorded.folder.lastPathComponent)).reprocessDisabledReason == "モデルを構成できません")
        core.inference = installedInference

        core.isShuttingDown = true
        let shuttingDown = try await inspect(core, context: context, folderID: recorded.folder.lastPathComponent)
        #expect(shuttingDown.reprocessDisabledReason == "終了処理中のため処理を開始できません")
        #expect(shuttingDown.exportDisabledReason == "終了処理中のため書き出しを開始できません")
        core.isShuttingDown = false

        guard case let .ready(attempt) = core.savedSessionOperations.beginExport(
            readable,
            isMaintainingStorage: false, cacheable: true
        ) else {
            Issue.record("expected export to start")
            return
        }
        #expect((try await inspect(core, context: context, folderID: recorded.folder.lastPathComponent)).exportDisabledReason == "このセッションは書き出し中です")
        let completed = core.savedSessionOperations.completeExport(
            attempt,
            result: SessionExportResult(folder: root.appending(path: "synthetic-export", directoryHint: .isDirectory), warning: nil)
        )
        #expect(completed)
        #expect((try await inspect(core, context: context, folderID: recorded.folder.lastPathComponent)).exportDisabledReason == nil)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func newProfilePreparationFailureStaysVisibleAndDisablesSessionActions() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let h = try await prepared(root, decisions: false)
        _ = try await recordAndProcess(in: h)
        let other = try await recordAndProcess(in: h)

        let failure = EngineAdapterError(
            code: .modelMissing, message: "再処理用モデルを準備できません", recoveryAction: .prepareModels, details: []
        )
        h.inference.holdPrepare()
        h.inference.failPrepare(with: failure)
        defer { h.inference.releasePrepare() }
        let changedSettings = try EngineSettings(
            schemaVersion: 1, source: .microphone, device: .default,
            threads: 2, lowHeat: false, decisionsEnabled: false, automaticExport: false, exportDestinationPath: nil
        )
        try await h.replaceSettings(changedSettings, expectedRevision: 1)
        try await h.inference.calls.changes.wait("model profile preparation starts") {
            h.inference.calls.count("prepare") == 2
        }
        h.inference.releasePrepare()
        await h.awaitModels()
        let failedState = try await h.state()
        #expect(failedState.presentation.preparationPhase == .failed)
        #expect(failedState.presentation.preparationStatusText == "準備できませんでした: \(failure.message)")
        let preparationAttempts = h.inference.calls.count("prepare")

        let newFailure = EngineAdapterError(
            code: failure.code, message: "新しいプロファイルのモデルを準備できません",
            recoveryAction: failure.recoveryAction, details: failure.details
        )
        h.inference.failPrepare(with: newFailure)
        try await h.replaceSettings(try engineTestSettings(decisions: true), expectedRevision: 2)
        await h.awaitModels()
        let newFailedState = try await h.state()
        #expect(newFailedState.presentation.preparationPhase == .failed)
        #expect(newFailedState.presentation.preparationStatusText == "準備できませんでした: \(newFailure.message)")
        #expect(h.inference.calls.count("prepare") == preparationAttempts + 1)

        let summary = try await inspect(h, folderID: other.folder.lastPathComponent)
        #expect(summary.statusText == "文字起こしあり・判定を再試行")
        #expect(summary.reprocessDisabledReason == "モデルの準備に失敗しました。「設定」の「モデルを準備」で再試行してください。")
        #expect(summary.retryDecisionsDisabledReason == "モデルの準備に失敗しました。「設定」の「モデルを準備」で再試行してください。")
        #expect(!h.app.core.processingQueue.containsProcessing(try #require(UUID(uuidString: other.id))))
        #expect(try await h.shutdown() == .shutdownRequested)
    }

    @Test func idleReleaseKeepsModelPreparationFailureVisible() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let h = try await prepared(root, decisions: false)
        let failure = EngineAdapterError(
            code: .modelMissing, message: "再処理用モデルを準備できません", recoveryAction: .prepareModels, details: []
        )
        h.inference.holdPrepare()
        h.inference.failPrepare(with: failure)
        defer { h.inference.releasePrepare() }
        let changedSettings = try EngineSettings(
            schemaVersion: 1, source: .microphone, device: .default,
            threads: 2, lowHeat: false, decisionsEnabled: false, automaticExport: false, exportDestinationPath: nil
        )
        try await h.replaceSettings(changedSettings, expectedRevision: 1)
        try await h.inference.calls.changes.wait("automatic model preparation starts") {
            h.inference.calls.count("prepare") == 2
        }
        h.inference.releasePrepare()
        await h.awaitModels()
        let failedState = try await h.state()
        #expect(failedState.presentation.preparationPhase == .failed)
        let failureText = try #require(failedState.presentation.preparationStatusText)

        h.app.core.processingDidChange(.drained)
        let idleReleaseTask = try #require(h.app.core.idleReleaseTask)
        await idleReleaseTask.value

        let releasedState = try await h.state()
        #expect(releasedState.presentation.preparationPhase == .failed)
        #expect(releasedState.presentation.preparationStatusText == failureText)
        #expect(try await h.shutdown() == .shutdownRequested)
    }

    @Test func byteLimitedListSnapshotPagesRemainStableAndRejectForeignCursors() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let core = harness.app.core
        let context = try requestContext(for: harness)
        do {
            _ = try await list(core, context: context, cursor: "no-retained-snapshot", limit: 100)
            Issue.record("a cursor without a retained list snapshot must fail")
        } catch let error as EngineCommandError {
            #expect(error.code == .invalidCursor)
        }

        let longReason = String(repeating: "あ", count: 100_000)
        var fixtures: [URL] = []
        for index in 0..<10 {
            let folder = try createSession(
                in: harness, source: .imported(originalFilename: "large-\(index).wav"),
                createdAt: Date(timeIntervalSince1970: 1_700_300_000 + Double(index * 60)), includeImportedOriginal: true
            )
            try await saveStatus(at: folder, state: .failed, reason: longReason)
            fixtures.append(folder)
        }
        let transcriptFolder = try createSession(
            in: harness, source: .imported(originalFilename: "transcript.wav"),
            createdAt: Date(timeIntervalSince1970: 1_700_400_000), includeImportedOriginal: true
        )
        let transcriptID = try SessionLayout(sessionURL: transcriptFolder).loadManifest().sessionID
        try await writeTranscriptHistory(at: transcriptFolder, sessionID: transcriptID, segmentCount: 55)

        let transcriptPage = try await core.read(
            EngineTranscriptReadPayload(
                sessionID: transcriptID.uuidString.lowercased(), revision: nil, cursor: nil, limit: 50
            ), context: context
        )
        let transcriptCursor = try #require(transcriptPage.nextCursor)

        let first = try await list(core, context: context, cursor: nil, limit: 100)
        #expect(first.sessions.count < 100)
        #expect(first.previousCursor == nil)
        #expect(first.nextCursor != nil)
        var forwardPages = [first]
        while let cursor = forwardPages.last?.nextCursor {
            forwardPages.append(try await list(core, context: context, cursor: cursor, limit: 100))
        }
        #expect(forwardPages.count >= 3)
        #expect(forwardPages.last?.nextCursor == nil)
        let expectedCatalogOrder = try await core.currentSessions().map { $0.sessionURL.lastPathComponent }
        let flattened = forwardPages.flatMap { $0.sessions.map(\.folderID) }
        #expect(flattened == expectedCatalogOrder)
        #expect(flattened.count == 11)

        for page in forwardPages {
            let output = try EngineOutput(
                version: 1, sequence: EngineID(UInt64.max), requestID: EngineID(UInt64.max),
                event: .completed(.sessionList(page))
            )
            let line = try EngineCodec.encodeOutput(output)
            #expect(line.count <= 1_048_576 + 1)
            #expect(line.last == 0x0A)
        }
        let firstNext = try #require(first.nextCursor)
        let repeatedSecond = try await list(core, context: context, cursor: firstNext, limit: 100)
        #expect(repeatedSecond == forwardPages[1])

        let firstLargeFolder = try #require(fixtures.first)
        try await saveStatus(at: firstLargeFolder, state: .failed, reason: "current-state")
        let currentInspect = try await inspect(core, context: context, folderID: firstLargeFolder.lastPathComponent)
        #expect(currentInspect.statusText == "再処理が必要: current-state")
        let snapshotSecond = try await list(core, context: context, cursor: firstNext, limit: 100)
        #expect(snapshotSecond == forwardPages[1])

        var backwardPages: [EngineSessionListResult] = []
        var backwardCursor = forwardPages.last?.previousCursor
        while let cursor = backwardCursor {
            let page = try await list(core, context: context, cursor: cursor, limit: 100)
            backwardPages.append(page)
            backwardCursor = page.previousCursor
        }
        #expect(backwardPages.count == forwardPages.count - 1)
        for (backward, expected) in zip(backwardPages, forwardPages.dropLast().reversed()) {
            #expect(backward.sessions == expected.sessions)
            #expect(backward.nextCursor == expected.nextCursor)
            #expect(backward.previousCursor == expected.previousCursor)
        }

        let oldForwardToken = try #require(first.nextCursor)
        let oldBackwardToken = try #require(forwardPages.last?.previousCursor)
        let externallyAdded = try createSession(
            in: harness, source: .imported(originalFilename: "external.wav"),
            createdAt: Date(timeIntervalSince1970: 1_700_500_000), includeImportedOriginal: true
        )
        let refreshedFirstPage = try await list(core, context: context, cursor: nil, limit: 100)
        #expect(refreshedFirstPage.sessions.contains { $0.folderID == externallyAdded.lastPathComponent })
        let refreshedFirstCursor = try #require(refreshedFirstPage.nextCursor)
        let refreshedSecondPageBeforeRejection = try await list(
            core, context: context, cursor: refreshedFirstCursor, limit: 100
        )
        do {
            _ = try await list(core, context: context, cursor: refreshedFirstCursor, limit: 99)
            Issue.record("a retained cursor cannot be reused with a changed limit")
        } catch let error as EngineCommandError {
            #expect(error.code == .invalidCursor)
        }
        let refreshedSecondPageAfterRejection = try await list(
            core, context: context, cursor: refreshedFirstCursor, limit: 100
        )
        #expect(refreshedSecondPageAfterRejection == refreshedSecondPageBeforeRejection)
        _ = try await list(core, context: context, cursor: nil, limit: 100)
        for cursor in [oldForwardToken, oldBackwardToken, "17", transcriptCursor] {
            do {
                _ = try await list(core, context: context, cursor: cursor, limit: 100)
                Issue.record("foreign or invalid list cursor should fail: \(cursor)")
            } catch let error as EngineCommandError {
                #expect(error.code == .invalidCursor)
            }
        }
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func listRejectsOneOversizedSummaryAndStopsAtTheRequestedHundredRows() async throws {
        let oversizedRoot = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: oversizedRoot) }
        let oversizedHarness = try await prepared(oversizedRoot, decisions: false)
        let oversized = try createSession(
            in: oversizedHarness, source: .imported(originalFilename: "too-large.wav"),
            createdAt: Date(timeIntervalSince1970: 1_700_500_000), includeImportedOriginal: true
        )
        try await saveStatus(at: oversized, state: .failed, reason: String(repeating: "あ", count: 400_000))
        do {
            _ = try await list(
                oversizedHarness.app.core, context: requestContext(for: oversizedHarness), cursor: nil, limit: 100
            )
            Issue.record("a single summary changedSettings than the output line must fail")
        } catch let error as EngineCommandError {
            #expect(error.code == .filesystem)
        }

        let oversizedContext = try requestContext(for: oversizedHarness)
        do {
            _ = try await inspect(
                oversizedHarness.app.core, context: oversizedContext, folderID: oversized.lastPathComponent
            )
            Issue.record("a single summary changedSettings than the output line must fail inspection")
        } catch let error as EngineCommandError {
            #expect(error.code == .filesystem)
            #expect(error.message == "保存済み録音の情報が大きすぎて詳細を返せません")
            #expect(error.stage == .recovery)
            #expect(error.recoveryAction == .inspectSession)
        }
        let inspectPayload = try EngineSessionInspectPayload(folderID: oversized.lastPathComponent)
        let inspectJSON = String(decoding: try JSONEncoder().encode(inspectPayload), as: UTF8.self)
        #expect(try await oversizedHarness.failureCode(of: "session.inspect", payload: inspectJSON) == .filesystem)
        _ = try await oversizedHarness.call("state.get")
        #expect(try await oversizedHarness.shutdown() == .shutdownRequested)

        let boundaryRoot = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: boundaryRoot) }
        let boundaryHarness = try await prepared(boundaryRoot, decisions: false)
        for index in 0..<101 {
            _ = try createSession(
                in: boundaryHarness, source: .imported(originalFilename: "boundary-\(index).wav"),
                createdAt: Date(timeIntervalSince1970: 1_700_600_000 + Double(index * 60)), includeImportedOriginal: false
            )
        }
        let context = try requestContext(for: boundaryHarness)
        let hundred = try await list(boundaryHarness.app.core, context: context, cursor: nil, limit: 100)
        #expect(hundred.sessions.count == 100)
        let finalCursor = try #require(hundred.nextCursor)
        let one = try await list(boundaryHarness.app.core, context: context, cursor: finalCursor, limit: 100)
        #expect(one.sessions.count == 1)
        #expect(one.nextCursor == nil)
        #expect(one.previousCursor != nil)
        #expect(try await boundaryHarness.shutdown() == .shutdownRequested)
    }

    private func writeTranscriptHistory(at sessionURL: URL, sessionID: UUID, segmentCount: Int) async throws {
        let layout = SessionLayout(sessionURL: sessionURL)
        let frameCount = Int64(segmentCount * 1_000)
        try SessionAudioStorageStore(layout: layout).save(.importedOriginal(
            try TimelineAudioInfo(committedFrames: frameCount, gapEvents: [])
        ))
        let writer = try SessionWriter(sessionURL: sessionURL)
        let segmentation = "history-seg"
        let asr = "history-asr"
        let runs = ActiveRuns(segmentation: segmentation, asr: asr)
        let provenance = RunProvenance(engine: "host-test-history", model: nil, version: "1", configuration: [:])
        let generation = PipelineGeneration(
            id: UUID(), runs: runs, sampleRate: CanonicalAudio.sampleRate,
            segmentationProvenance: provenance, asrProvenance: provenance
        )
        try await writer.append(generation.startEvent(sessionID: sessionID))
        try await writer.append(EventDraft(
            eventType: "processing.run.started", sessionID: sessionID, processingRunID: segmentation,
            payload: ProcessingRunStartedPayload(stage: .segmentation, provenance: provenance)
        ))
        try await writer.append(EventDraft(
            eventType: "processing.run.started", sessionID: sessionID, processingRunID: asr,
            payload: ProcessingRunStartedPayload(stage: .asr, provenance: provenance)
        ))
        for index in 0..<segmentCount {
            let start = Int64(index * 1_000)
            let segment = SegmentReference(
                segmentationRunID: segmentation, segmentID: "history-\(index)", speechRanges: [start..<(start + 900)]
            )
            try await writer.append(EventDraft.segmentCreated(sessionID: sessionID, segment: segment))
            try await writer.append(EventDraft(
                eventType: "asr.completed", sessionID: sessionID, processingRunID: asr,
                segmentationRunID: segmentation, segmentID: segment.segmentID,
                sourceStartFrame: segment.startFrame, sourceEndFrame: segment.endFrame,
                payload: ASRCompletedEventPayload(
                    text: "履歴の文字起こし \(index)。", detectedLanguage: "ja", provenance: provenance
                )
            ))
        }
        try await writer.append(EventDraft(
            eventType: "segmentation.input.sealed", sessionID: sessionID, segmentationRunID: segmentation,
            payload: SegmentationInputSealedPayload(frameCount: frameCount)
        ))
        try await writer.append(EventDraft(
            eventType: "segmentation.completed", sessionID: sessionID, segmentationRunID: segmentation,
            payload: SegmentationCompletedPayload(consumedFrames: frameCount, segmentCount: segmentCount)
        ))
        try await writer.append(EventDraft(
            eventType: "processing.run.completed", sessionID: sessionID, processingRunID: segmentation,
            payload: ProcessingRunCompletedPayload(stage: .segmentation, succeeded: true, completedCount: segmentCount, failedCount: 0)
        ))
        try await writer.append(EventDraft(
            eventType: "processing.run.completed", sessionID: sessionID, processingRunID: asr,
            payload: ProcessingRunCompletedPayload(stage: .asr, succeeded: true, completedCount: segmentCount, failedCount: 0)
        ))
        try ProcessingMetadataStore(sessionURL: sessionURL).save(ProcessingMetadata(
            generationID: generation.id, state: .complete, failureReason: nil
        ))
    }

    private func failingExportHarness(_ root: URL, exportPath: String) async throws -> ApplicationHarness {
        let exporter = SessionExporter(operations: SessionExporter.DirectoryOperations(
            remove: SessionExporter.DirectoryOperations.live.remove,
            rename: { _, _, _ in throw ExportWriteRefused() }
        ))
        let harness = ApplicationHarness(root: root, sessionExporter: exporter)
        harness.start()
        try await harness.hello()
        try await harness.replaceSettings(try engineTestSettings(decisions: false), expectedRevision: nil)
        await harness.awaitModels()
        try await harness.replaceSettings(try engineTestSettings(decisions: false, exportPath: exportPath), expectedRevision: 1)
        return harness
    }

    private func exportExpectingFailure(_ harness: ApplicationHarness, sessionID: String, destination: String) async throws {
        let payload = try EngineExportPayload(sessionID: sessionID, destinationPath: destination)
        let json = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        do {
            _ = try await harness.call("session.export", payload: json)
            Issue.record("session.export must fail")
        } catch is CommandFailure {}
    }

    @Test func settingsReplaceWithTheSameDestinationInAnotherSpellingKeepsTheInFlightExport() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        let sessionID = try #require(UUID(uuidString: recorded.id))
        let destination = root.appending(path: "export-A", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try await harness.replaceSettings(try engineTestSettings(exportPath: destination.path), expectedRevision: 1)

        let gate = harness.sessionBundleExportGate
        await gate.arm()
        defer { Task { await gate.release() } }
        let payload = try EngineExportPayload(sessionID: recorded.id, destinationPath: destination.path)
        let json = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        let export = Task { try await harness.call("session.export", payload: json) }
        await gate.waitUntilSuspended()
        try await harness.replaceSettings(
            try engineTestSettings(exportPath: destination.path + "/"), expectedRevision: 2
        )
        await gate.release()
        _ = try await export.value

        guard case .exported = harness.app.core.savedSessionOperations.exports[sessionID] else {
            Issue.record("a respelled but identical destination must keep the export cached")
            return
        }
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    #if !os(Windows)
    @Test(arguments: [(true, ""), (false, ""), (false, "/unused/..")])
    func exportFailureIsCachedWhenTheDestinationIsTheConfiguredOneThroughASymlink(
        destinationExists: Bool, parentSuffix: String
    ) async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let parentReal = root.appending(path: "parent-real", directoryHint: .isDirectory)
        let parentLink = root.appending(path: "parent-link", directoryHint: .isDirectory)
        let realDestination = parentReal.appending(path: "dest/nested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: destinationExists ? realDestination : parentReal, withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: parentReal)
        let configured = parentLink.path + parentSuffix + "/dest/nested"
        #expect(try ExportDestinationIdentity.isSame(configured, realDestination.path))
        let harness = try await failingExportHarness(root, exportPath: configured)
        let recorded = try await recordAndProcess(in: harness)
        let sessionID = try #require(UUID(uuidString: recorded.id))

        try await exportExpectingFailure(harness, sessionID: recorded.id, destination: realDestination.path)

        #expect(harness.app.core.savedSessionOperations.exports[sessionID] == .failed("export write refused"))
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    #if canImport(Darwin)
    // macOS volumes are case-insensitive by default; Linux CI volumes are case-sensitive.
    @Test func exportFailureIsCachedWhenTheDestinationDiffersOnlyInCaseOnACaseInsensitiveVolume() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let upper = root.appending(path: "Export-A", directoryHint: .isDirectory)
        let lower = root.appending(path: "export-a", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: upper, withIntermediateDirectories: true)
        try #require(FileManager.default.fileExists(atPath: lower.path), "requires a case-insensitive volume")
        let harness = try await failingExportHarness(root, exportPath: upper.path)
        let recorded = try await recordAndProcess(in: harness)
        let sessionID = try #require(UUID(uuidString: recorded.id))

        try await exportExpectingFailure(harness, sessionID: recorded.id, destination: lower.path)

        #expect(harness.app.core.savedSessionOperations.exports[sessionID] == .failed("export write refused"))
        #expect(try await harness.shutdown() == .shutdownRequested)
    }
    #endif
    #endif

    @Test(arguments: [false, true])
    func exportToADestinationOtherThanTheConfiguredOneDoesNotChangeTheCache(hasCachedFailure: Bool) async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        let sessionID = try #require(UUID(uuidString: recorded.id))
        let configured = root.appending(path: "configured", directoryHint: .isDirectory)
        let other = root.appending(path: "other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: configured, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try await harness.replaceSettings(try engineTestSettings(exportPath: configured.path), expectedRevision: 1)
        if hasCachedFailure {
            harness.app.core.savedSessionOperations.recordExistingExport(.failed("export write refused"), sessionID: sessionID)
        }

        let payload = try EngineExportPayload(sessionID: recorded.id, destinationPath: other.path)
        let json = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        let gate = harness.sessionBundleExportGate
        await gate.arm()
        defer { Task { await gate.release() } }
        let export = Task { try await harness.call("session.export", payload: json) }
        await gate.waitUntilSuspended()
        #expect(harness.app.core.savedSessionOperations.exports[sessionID] == .exporting)
        await gate.release()
        _ = try await export.value

        #expect(FileManager.default.fileExists(atPath: other.appending(path: recorded.folder.lastPathComponent).path))
        let expectedCache: SessionExportState? = hasCachedFailure ? .failed("export write refused") : nil
        #expect(harness.app.core.savedSessionOperations.exports[sessionID] == expectedCache)
        let inspected = try await inspect(harness, folderID: recorded.folder.lastPathComponent)
        #expect(inspected.error?.message == (hasCachedFailure ? "export write refused" : nil))
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

    @Test func blockedExportToADestinationOtherThanTheConfiguredOneDoesNotPoisonTheCache() async throws {
        let root = try ApplicationHarness.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = try await prepared(root, decisions: false)
        let recorded = try await recordAndProcess(in: harness)
        let sessionID = try #require(UUID(uuidString: recorded.id))
        let configured = root.appending(path: "configured", directoryHint: .isDirectory)
        let other = root.appending(path: "other", directoryHint: .isDirectory)
        try await harness.replaceSettings(try engineTestSettings(exportPath: configured.path), expectedRevision: 1)
        let core = harness.app.core
        let recordedSession = try await core.readableSession(sessionID)
        core.savedSessionOperations.replaceSessions([.readable(SavedSession(
            sessionID: sessionID, sessionURL: recorded.folder, createdAt: recordedSession.createdAt,
            source: recordedSession.source, duration: recordedSession.duration,
            audio: .available(.recordedPCM(AudioCheckpoint(
                committedFrames: 32_000, sampleRate: 16_000, channelCount: 1, sampleFormat: .float32LE,
                chunkFiles: ["chunk-000000.f32le"], chunkFrameCounts: [32_000], gapEvents: []
            ))),
            hasTranscriptRows: true, processingStatus: .complete
        ))])
        core.savedSessionsAreStale = false
        core.processingCoordinator.beginStorageMaintenance()

        let payload = try EngineExportPayload(sessionID: recorded.id, destinationPath: other.path)
        let json = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        do {
            _ = try await harness.call("session.export", payload: json)
            Issue.record("session.export must be refused during storage maintenance")
        } catch let error as CommandFailure {
            #expect(error.failure.code == .busy)
            #expect(error.failure.message == "保存済み録音の音声を整理しています。整理が終わってから書き出してください")
        }
        #expect(core.savedSessionOperations.exports[sessionID] == nil)
        #expect(try await harness.shutdown() == .shutdownRequested)
    }

}

private struct PreviousBundleRemovalRefused: Error, LocalizedError {
    var errorDescription: String? { "cleanup refused" }
}

private struct ExportWriteRefused: Error, LocalizedError {
    var errorDescription: String? { "export write refused" }
}
