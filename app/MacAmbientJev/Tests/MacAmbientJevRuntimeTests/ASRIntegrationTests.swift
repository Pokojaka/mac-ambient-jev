import AVFoundation
import Foundation
import Testing
import MacAmbientJevPipeline
@testable import MacAmbientJevCore
@testable import MacAmbientJevRuntime

@Suite
struct ASRIntegrationTests {
    @Test(
        .enabled(
            if: realModelTestsEnabled,
            "Set RUN_MODEL_TESTS=1 to run the real-model ASR smoke test."
        )
    )
    func haasASRLoadsModelAndTranscribesJapaneseAudio() async throws {
        let environment = ProcessInfo.processInfo.environment
        _ = try #require(
            environment["MAC_AMBIENT_JEV_TEST_APP_SUPPORT"],
            "MAC_AMBIENT_JEV_TEST_APP_SUPPORT must name an isolated absolute root."
        )
        let models = try realModelStore()
        let audioPath = try #require(
            environment["ASR_SMOKE_AUDIO"],
            "ASR_SMOKE_AUDIO must point to an explicit absolute WAV path."
        )
        try #require(audioPath.hasPrefix("/"))
        let audioURL = URL(fileURLWithPath: audioPath)
        try #require(FileManager.default.isReadableFile(atPath: audioURL.path))

        let audioFile = try AVAudioFile(forReading: audioURL)
        let format = audioFile.processingFormat
        try #require(format.sampleRate == 16_000)
        try #require(format.channelCount == 1)
        try #require(audioFile.length > 0)
        try #require(audioFile.length <= Int64(format.sampleRate * ASRAudioInput.maximumDurationSeconds))

        let buffer = try #require(
            AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(audioFile.length)
            )
        )
        try audioFile.read(into: buffer)
        let channels = try #require(buffer.floatChannelData)
        let samples = Array(
            UnsafeBufferPointer(
                start: channels[0],
                count: Int(buffer.frameLength)
            )
        )

        let engine = SessionProcessingEngines.production(models: models, compute: .cpu).asr
        try await engine.prepare()
        let result = try await engine.transcribe(
            ASRAudioInput(samples: samples, sampleRate: Int(format.sampleRate))
        )
        await engine.unload()

        let transcript = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!transcript.isEmpty)
        #expect(
            transcript.range(
                of: #"[ぁ-ゟ゠-ヿ一-龯]"#,
                options: .regularExpression
            ) != nil
        )
    }
}
