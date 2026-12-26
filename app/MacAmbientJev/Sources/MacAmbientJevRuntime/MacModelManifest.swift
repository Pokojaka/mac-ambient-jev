import Foundation
import MacAmbientJevCore
import MacAmbientJevHaasASR

public enum MacModelManifest {
    public static func bundled() throws -> [MacModel: ModelManifestEntry] {
        Dictionary(uniqueKeysWithValues: try MacModel.allCases.map { model in
            switch model {
            case .asr: (model, try HaasASRModel.manifest())
            case .asrGPUEncoder: (model, try entry(resource: "haas_coreml_encoder_model"))
            case .vad: (model, try entry(resource: "fluid_vad_model"))
            }
        })
    }

    private static func entry(resource: String) throws -> ModelManifestEntry {
        guard let url = Bundle.module.url(forResource: resource, withExtension: "json", subdirectory: "Resources") else {
            throw ModelManifestError.invalid("同梱モデルマニフェスト Resources/\(resource).json が見つかりません")
        }
        return try ModelManifest.decodeEntry(Data(contentsOf: url))
    }
}
