import MacAmbientJevCore
import MacAmbientJevPipeline
import MacAmbientJevHaasASR

public extension SessionProcessingEngines {
    /// Creates the production engines used by the app and command-line tools. They load only the
    /// models `models` has verified and never download.
    static func production(models: MacModelStore, compute: MacASRCompute) -> SessionProcessingEngines {
        let encoder: HaasEncoderSource = switch compute {
        case .cpu: .onnxCPU
        case .gpu: .external(coreMLEncoder(models: models))
        }
        return SessionProcessingEngines(
            asr: HaasASREngine(
                modelCommit: models.entry(.asr).commit, intraOpThreads: HaasASREngine.macIntraOpThreads, encoder: encoder) {
                HaasASRModelFiles(verifiedDirectory: try await models.verifiedDirectory(.asr))
            },
            sessionVAD: FluidSessionVADSegmenter(models: models)
        )
    }

    private static func coreMLEncoder(models: MacModelStore) -> HaasExternalEncoder {
        let commit = models.entry(.asrGPUEncoder).commit
        return HaasExternalEncoder(
            runtime: "coreml",
            model: "third-intelligence/Haas-ja-v1.5-CoreML/Haas-ja-v1.5-int8",
            modelCommit: commit,
            configuration: ["encoder_compute_units": "cpuAndGPU"]
        ) {
            try CoreMLHaasEncoderLoader(
                verifiedDirectory: try await models.verifiedDirectory(.asrGPUEncoder),
                commit: commit,
                compiledModelsRoot: models.compiledModelsRoot
            ).load()
        }
    }
}
