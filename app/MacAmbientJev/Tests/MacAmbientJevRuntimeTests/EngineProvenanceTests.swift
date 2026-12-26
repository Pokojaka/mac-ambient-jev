import Foundation
import MacAmbientJevCore
import MacAmbientJevPipeline
import Testing
@testable import MacAmbientJevRuntime

private struct ResolvedPin: Decodable {
    struct State: Decodable {
        let version: String?
    }

    let identity: String
    let state: State
}

private struct ResolvedPackages: Decodable {
    let pins: [ResolvedPin]
}

private func resolvedPin(_ identity: String) throws -> ResolvedPin {
    let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let resolved = try JSONDecoder().decode(
        ResolvedPackages.self,
        from: Data(contentsOf: packageRoot.appending(path: "Package.resolved"))
    )
    return try #require(resolved.pins.first { $0.identity == identity })
}

@Test
func productionEngineProvenanceNamesHaasAndResolvedFluidAudioPin() throws {
    let fluidAudio = try #require(try resolvedPin("fluidaudio").state.version)
    let paths = AppPaths(
        applicationSupportURL: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
        cacheURL: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
        sessionsRootOverride: nil
    )

    let models = try MacModelStore(paths: paths)
    let production = SessionProcessingEngines.production(models: models, compute: .cpu)
    #expect(production.asr.provenance == RunProvenance(
        engine: "onnxruntime-haas-tdt",
        model: "third-intelligence/Haas-ja-v1.5-ONNX/Haas-ja-v1.5-int8",
        version: "haas-ja-v1.5@c456bae7792f550169e40c6141ce311f112795c7+onnxruntime@1.31.0",
        configuration: [
            "language": "ja",
            "decoding": "tdt-greedy",
            "output_style": "verbatim",
            "max_symbols_per_frame": "10",
            "intra_op_threads": "4",
            "minimum_input_seconds": "0.02",
            "maximum_input_seconds": "30.0",
        ]
    ))
    #expect(production.sessionVAD.provenance.version == "FluidAudio@\(fluidAudio)")

    let gpu = SessionProcessingEngines.production(models: models, compute: .gpu)
    #expect(gpu.asr.provenance == RunProvenance(
        engine: "coreml-haas-tdt",
        model: "third-intelligence/Haas-ja-v1.5-CoreML/Haas-ja-v1.5-int8",
        version: "haas-ja-v1.5@d94a9ea278fe0b23d2e4fcc3c4d5e11d547ee061+decoder@c456bae7792f550169e40c6141ce311f112795c7+onnxruntime@1.31.0",
        configuration: production.asr.provenance.configuration.merging(["encoder_compute_units": "cpuAndGPU"]) { $1 }
    ))
}
