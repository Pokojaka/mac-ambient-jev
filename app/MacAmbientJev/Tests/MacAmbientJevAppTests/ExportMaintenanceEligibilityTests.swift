import Foundation
import Testing
@testable import MacAmbientJev
import MacAmbientJevCore
import MacAmbientJevRuntime

@MainActor
@Suite(.timeLimit(.minutes(10)))
struct ExportMaintenanceEligibilityTests {
    @Test func unexportablePCMReportsItsOwnReasonDuringMaintenance() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(applicationSupportURL: root, cacheURL: root, sessionsRootOverride: root)
        let (defaults, suiteName) = try temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let state = AppState(
            paths: paths, captureEngine: FakeAppCaptureEngine(), microphoneAccess: { false },
            pausesProcessing: true, userDefaults: defaults, engines: productionEngines(paths: paths),
            modelProvisioning: ReadyModelProvisioning(), makeLiveVADSession: idleLiveVADFactory(),
            thermalMonitor: TestThermalMonitor(.nominal),
            liveTranscriptionSleep: { try await Task.sleep(for: $0) }
        )
        let checkpoint = AudioCheckpoint(
            committedFrames: 16_000, sampleRate: 16_000, channelCount: 1, sampleFormat: .float32LE,
            chunkFiles: [], chunkFrameCounts: [], gapEvents: []
        )
        let corruptedPCM = SavedSession(
            sessionID: UUID(), sessionURL: root.appending(path: "corrupted", directoryHint: .isDirectory),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000), source: .recording(.microphone),
            duration: .seconds(1), audio: .available(.recordedPCM(checkpoint)),
            hasTranscriptRows: false, processingStatus: .corrupted("events.jsonl corrupted")
        )
        let unprocessedPCM = SavedSession(
            sessionID: UUID(), sessionURL: root.appending(path: "unprocessed", directoryHint: .isDirectory),
            createdAt: Date(timeIntervalSince1970: 1_700_000_001), source: .recording(.microphone),
            duration: .seconds(1), audio: .available(.recordedPCM(checkpoint)),
            hasTranscriptRows: false, processingStatus: .notProcessed
        )
        let noTranscriptPCM = SavedSession(
            sessionID: UUID(), sessionURL: root.appending(path: "empty", directoryHint: .isDirectory),
            createdAt: Date(timeIntervalSince1970: 1_700_000_002), source: .recording(.microphone),
            duration: .seconds(1), audio: .available(.recordedPCM(checkpoint)),
            hasTranscriptRows: false, processingStatus: .complete
        )
        state.processingCoordinator.beginStorageMaintenance()

        for session in [corruptedPCM, unprocessedPCM, noTranscriptPCM] {
            let reason = try #require(session.exportUnavailableReasonBesidesCompaction)
            await state.export(session)
            #expect(state.processingStatusText == "書き出せませんでした: \(reason)")
            #expect(state.sessionExports[session.sessionID] == nil)
        }
    }
}
