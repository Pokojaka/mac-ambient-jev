import Foundation
import Testing
@testable import MacAmbientJev
import MacAmbientJevCore
import MacAmbientJevPipeline
import MacAmbientJevRuntime

/// Models that stay missing until the test releases or fails the download.
private actor ModelDownload: ModelProvisioning {
    private struct Failed: LocalizedError { let errorDescription: String? = "テスト" }
    private var result: Result<Void, any Error>?
    private var waiters: [CheckedContinuation<Void, any Error>] = []

    nonisolated func byteCount(_ model: MacModel) -> Int64 { 10 }
    nonisolated func isFetched(_ model: MacModel) -> Bool { false }
    func fetch(_ model: MacModel, progress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        if let result { return try result.get() }
        try await withCheckedThrowingContinuation { waiters.append($0) }
    }
    func verify(_ model: MacModel) async throws {}

    func finish() { end(.success(())) }
    func fail() { end(.failure(Failed())) }
    private func end(_ result: Result<Void, any Error>) {
        self.result = result
        waiters.forEach { $0.resume(with: result) }
        waiters = []
    }
}

private actor SilentASR: ASREngine {
    nonisolated let provenance = RunProvenance(engine: "fake-asr", model: nil, version: "test", configuration: [:])
    func prepare() async throws {}
    func transcribe(_ input: ASRAudioInput) async throws -> ASRResult { ASRResult(text: "", detectedLanguage: nil) }
    func unload() async {}
}

private struct NoopVAD: SessionVADSegmenter {
    let provenance = RunProvenance(engine: "fake-vad", model: nil, version: "test", configuration: [:])
    func segment(reader: any TimelineAudioReading, runID: String) async throws -> [SegmentReference] { [] }
}

@MainActor
private func makeState(
    paths: AppPaths, defaults: UserDefaults, engine: FakeAppCaptureEngine = FakeAppCaptureEngine(),
    provisioning: any ModelProvisioning = ReadyModelProvisioning(), pausesProcessing: Bool = false
) -> AppState {
    AppState(
        paths: paths, captureEngine: engine, microphoneAccess: { true },
        pausesProcessing: pausesProcessing, userDefaults: defaults,
        engines: SessionProcessingEngines(asr: SilentASR(), sessionVAD: NoopVAD()),
        modelProvisioning: provisioning, makeLiveVADSession: idleLiveVADFactory(),
        thermalMonitor: TestThermalMonitor(.nominal),
        liveTranscriptionSleep: { try await Task.sleep(for: $0) }
    )
}

@MainActor
@Test("a launch with earlier recordings points to them, and a first launch does not")
func launchPointsToSavedRecordings() throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    #expect(makeState(paths: paths, defaults: defaults, pausesProcessing: true).emptyTranscriptMessage == .nothingRecorded)

    let session = try SessionBootstrapper(fileManager: .default).createSession(
        paths: paths, sessionID: UUID(), source: .recording(.microphone),
        createdAt: Date(), timeZone: TimeZone(secondsFromGMT: 0)!
    )
    let state = makeState(paths: paths, defaults: defaults, pausesProcessing: true)
    #expect(state.emptyTranscriptMessage == .savedRecordings)

    try FileManager.default.removeItem(at: session)
    state.refreshSavedSessions()
    #expect(state.emptyTranscriptMessage == .nothingRecorded)
}

@MainActor
@Test("a recording started without the models says that text comes after the stop, and does not blame the microphone",
      .timeLimit(.minutes(10)))
func recordingWithoutModelsExplainsTheMissingText() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let engine = FakeAppCaptureEngine()
    engine.stopResult = cleanStopResult(testCheckpoint())
    let download = ModelDownload()
    let state = makeState(paths: paths, defaults: defaults, engine: engine, provisioning: download)
    await state.startupMaintenanceTask?.value

    await state.startRecording()
    #expect(state.isRecording)
    #expect(state.isRecordingWithoutLiveText)
    #expect(state.emptyTranscriptMessage == .recordingContinues(
        "初回はモデルの準備が必要なため、録音中は文字が出ません。録音を止めて準備が終わると、全文がここに出ます。"
    ))
    #expect(state.processingStatusText == "録音中は文字が出ません。停止後に全文を文字起こしします")

    await download.finish()
    await state.modelPreparer.runTask?.value
    #expect(state.modelPreparation.phase == .ready)
    #expect(state.emptyTranscriptMessage == .recordingContinues(
        "準備が終わりました。この録音は、止めると全文がここに出ます。次の録音からは、話しながら文字が出ます。"
    ))

    await state.stopRecording()
    #expect(!state.isRecordingWithoutLiveText)
    #expect(state.statusText == "録音を保存しました（00:01）")
    #expect(state.statusTone == .neutral)
    await state.processingCoordinator.waitUntilIdle()
}

@MainActor
@Test("after the stop the main window says that the text is still coming", .timeLimit(.minutes(10)))
func stoppedRecordingWaitsForTheModels() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let engine = FakeAppCaptureEngine()
    engine.stopResult = cleanStopResult(testCheckpoint())
    let download = ModelDownload()
    let state = makeState(paths: paths, defaults: defaults, engine: engine, provisioning: download)
    await state.startupMaintenanceTask?.value

    await state.startRecording()
    await state.stopRecording()
    await state.processingCoordinator.waitUntilIdle()
    #expect(state.emptyTranscriptMessage == .queued("モデルの取得後に文字起こしします"))

    await download.finish()
    await state.modelPreparer.runTask?.value
    await state.processingCoordinator.waitUntilIdle()
}

@MainActor
@Test("a failed model download during a recording says how to get the text", .timeLimit(.minutes(10)))
func failedModelsExplainTheRetry() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let engine = FakeAppCaptureEngine()
    engine.stopResult = cleanStopResult(testCheckpoint())
    let download = ModelDownload()
    let state = makeState(paths: paths, defaults: defaults, engine: engine, provisioning: download)
    await state.startupMaintenanceTask?.value

    await state.startRecording()
    await download.fail()
    await state.modelPreparer.runTask?.value
    #expect(state.emptyTranscriptMessage == .recordingContinues(
        "モデルを準備できなかったため、文字はまだ出ません。設定の「モデルを取得」でやり直すと、録音を止めた後に全文が出ます。"
    ))
    await state.stopRecording()
    await state.processingCoordinator.waitUntilIdle()
}

@MainActor
@Test("a recording with ready models says when text appears, and says so when live text stopped", .timeLimit(.minutes(10)))
func recordingWithModelsSaysWhenTextAppears() async throws {
    let (root, paths) = temporaryRecordingPaths()
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, suiteName) = try temporaryDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let engine = FakeAppCaptureEngine()
    engine.stopResult = cleanStopResult(testCheckpoint())
    let state = makeState(paths: paths, defaults: defaults, engine: engine)
    await state.startupMaintenanceTask?.value

    await state.startRecording()
    await state.modelPreparer.runTask?.value
    #expect(state.emptyTranscriptMessage == .recordingContinues(
        "話した内容は、区切りごとにここに出ます。最初の文字が出るまで、30秒以上かかることがあります。"
    ))
    state.liveTranscription.vadFailureText = "テスト"
    #expect(state.emptyTranscriptMessage == .recordingContinues(
        "録音中の文字起こしは止まりました。録音を止めた後に、残りを文字起こしします。"
    ))
    await state.stopRecording()
    await state.processingCoordinator.waitUntilIdle()
}
