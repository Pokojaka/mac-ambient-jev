import AVFoundation
import CoreML
import Foundation
import Testing
import MacAmbientJevCore
import MacAmbientJevHaasASR
@testable import MacAmbientJevRuntime

private func footprint() -> (now: Double, peak: Double) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) { p in
        p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return (Double(info.phys_footprint) / 1e6, Double(info.ledger_phys_footprint_peak) / 1e6)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["TRIAL_BACKEND"] != nil))
func gpuTrial() async throws {
    let env = ProcessInfo.processInfo.environment
    let backend = env["TRIAL_BACKEND"]!, root = URL(fileURLWithPath: env["TRIAL_ROOT"]!, isDirectory: true)
    let files = HaasASRModelFiles(verifiedDirectory: root.appending(path: "models/onnx", directoryHint: .isDirectory))
    let source: HaasEncoderSource = backend == "cpu" ? .onnxCPU : .external(HaasExternalEncoder(
        runtime: "coreml", model: backend, modelCommit: "trial", configuration: [:]
    ) {
        try CoreMLHaasEncoderLoader(verifiedDirectory: root.appending(path: "models/\(backend)"), commit: backend,
            compiledModelsRoot: root.appending(path: "compiled")).load()
    })
    let clock = ContinuousClock()
    func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
    let engine = HaasASREngine(modelCommit: "trial", intraOpThreads: 4, encoder: source) { files }
    var t = clock.now
    try await engine.prepare()
    let load = ms(clock.now - t), loaded = footprint()
    var clips: [[String: Any]] = []
    let wavs = try FileManager.default.contentsOfDirectory(at: root.appending(path: "wavs"), includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "wav" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    for round in 0..<3 {
        for wav in wavs {
            let file = try AVAudioFile(forReading: wav)
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            try file.read(into: buffer)
            let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
            t = clock.now
            let text = try await engine.transcribe(ASRAudioInput(samples: samples, sampleRate: 16_000)).text
            clips.append(["name": wav.lastPathComponent, "round": round, "seconds": Double(samples.count) / 16_000,
                          "ms": ms(clock.now - t), "text": text])
        }
    }
    let end = footprint()
    await engine.unload()
    t = clock.now
    let again = HaasASREngine(modelCommit: "trial", intraOpThreads: 4, encoder: source) { files }
    try await again.prepare()
    let result: [String: Any] = ["backend": backend, "load_ms": load, "reload_ms": ms(clock.now - t), "loaded_mb": loaded.now,
                                 "end_mb": end.now, "peak_mb": end.peak, "clips": clips]
    try JSONSerialization.data(withJSONObject: result, options: [.withoutEscapingSlashes]).write(to: root.appending(path: "\(env["TRIAL_OUT"]!).json"))
}
