import Foundation
import MacAmbientJevCore

public struct HaasASRModelFiles: Sendable, Equatable {
    let encoder: URL
    let decoderStep: URL
    let decoderJoint: URL
    let tokenizer: URL

    public init(verifiedDirectory: URL) {
        let modelDirectory = verifiedDirectory.appendingPathComponent("Haas-ja-v1.5-int8")
        encoder = modelDirectory.appendingPathComponent("encoder.onnx")
        decoderStep = modelDirectory.appendingPathComponent("decoder_step.onnx")
        decoderJoint = modelDirectory.appendingPathComponent("decoder_joint.onnx")
        tokenizer = modelDirectory.appendingPathComponent("tokenizer.json")
    }
}

public enum HaasASRModel {
    public static func manifest() throws -> ModelManifestEntry {
        guard let url = Bundle.module.url(
            forResource: "haas_asr_model",
            withExtension: "json",
            subdirectory: "Resources"
        ) else {
            throw ModelManifestError.invalid("同梱モデルマニフェスト Resources/haas_asr_model.json が見つかりません")
        }
        return try ModelManifest.decodeEntry(Data(contentsOf: url))
    }
}
