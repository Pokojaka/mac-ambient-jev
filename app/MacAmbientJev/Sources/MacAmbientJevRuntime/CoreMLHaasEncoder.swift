import CoreML
import Foundation
import MacAmbientJevHaasASR

enum CoreMLHaasEncoderError: Error, LocalizedError {
    case unavailable(String)
    case invalidOutput(String)

    var errorDescription: String? {
        switch self {
        case let .unavailable(detail):
            "GPU 用の音声認識モデルを読み込めません（\(detail)）。設定の「音声認識に GPU を使う」を切ってアプリを開き直すと、CPU で文字起こしできます。"
        case let .invalidOutput(detail):
            "GPU の音声認識の計算結果が不正です（\(detail)）。設定の「音声認識に GPU を使う」を切ってアプリを開き直すと、CPU で文字起こしできます。"
        }
    }
}

/// The pinned Haas encoder in Core ML with the `cpuAndGPU` compute units.
///
/// The model has one function per fixed input length. Audio is padded to the shortest function that
/// holds it, and the model masks the padding. Every function is loaded and run once by `init`, so a
/// GPU that cannot run the model fails there and not during a recording.
final class CoreMLHaasEncoder: HaasEncoder {
    /// Input lengths in mel frames (10 ms each). The longest holds the 30-second ASR limit.
    static let windows = (ProcessInfo.processInfo.environment["TRIAL_WINDOWS"] ?? "512,1008,2000,3008").split(separator: ",").map { Int($0)! }
    static let computeUnits = MLComputeUnits.cpuAndGPU
    private static let speakerEmbeddingSize = 192

    private let functions: [(window: Int, model: MLModel)]

    init(compiledModel: URL) throws {
        do {
            functions = try Self.windows.map { window in
                let configuration = MLModelConfiguration()
                configuration.computeUnits = Self.computeUnits
                configuration.functionName = "window_\(window)"
                return (window, try MLModel(contentsOf: compiledModel, configuration: configuration))
            }
        } catch {
            throw CoreMLHaasEncoderError.unavailable(error.localizedDescription)
        }
        let silence = HaasMelFeatures(values: [Float](repeating: 0, count: HaasMelFeatures.bins), frameCount: 1)
        for (window, model) in functions {
            _ = try Self.run(model, window: window, mel: silence)
        }
    }

    func encode(_ mel: HaasMelFeatures) throws -> HaasEncodedAudio {
        guard let (window, model) = functions.first(where: { $0.window >= mel.frameCount }) else {
            throw CoreMLHaasEncoderError.invalidOutput("入力 \(mel.frameCount) フレームが上限を超えています")
        }
        return try Self.run(model, window: window, mel: mel)
    }

    /// Bin-major rows of `frameCount` values, each padded with zeros to `window` values.
    static func padded(_ mel: HaasMelFeatures, window: Int) -> [Float] {
        var values = [Float](repeating: 0, count: HaasMelFeatures.bins * window)
        for bin in 0..<HaasMelFeatures.bins {
            let source = bin * mel.frameCount
            values.replaceSubrange(
                (bin * window)..<(bin * window + mel.frameCount), with: mel.values[source..<(source + mel.frameCount)]
            )
        }
        return values
    }

    private static func run(_ model: MLModel, window: Int, mel: HaasMelFeatures) throws -> HaasEncodedAudio {
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "mel": MLFeatureValue(shapedArray: MLShapedArray<Float>(
                scalars: padded(mel, window: window), shape: [1, HaasMelFeatures.bins, window]
            )),
            "length": MLFeatureValue(shapedArray: MLShapedArray<Int32>(scalars: [Int32(mel.frameCount)], shape: [1])),
            "speaker_embedding": MLFeatureValue(shapedArray: MLShapedArray<Float>(
                repeating: 0, shape: [1, speakerEmbeddingSize]
            )),
            "speaker_weight": MLFeatureValue(shapedArray: MLShapedArray<Float>(repeating: 0, shape: [1])),
        ])
        let output = try model.prediction(from: input)
        guard let encoded = output.featureValue(for: "encoded_projected")?.multiArrayValue,
              let length = output.featureValue(for: "encoded_length")?.multiArrayValue, length.count == 1,
              encoded.shape.count == 3, encoded.shape[0] == 1,
              encoded.shape[2].intValue == HaasEncodedAudio.width,
              (0...encoded.shape[1].intValue).contains(length[0].intValue) else {
            throw CoreMLHaasEncoderError.invalidOutput("出力の形が違います")
        }
        let frameCount = length[0].intValue
        let frames = Array(MLShapedArray<Float>(converting: encoded).scalars.prefix(frameCount * HaasEncodedAudio.width))
        guard frames.allSatisfy(\.isFinite) else {
            throw CoreMLHaasEncoderError.invalidOutput("数値でない値があります")
        }
        return HaasEncodedAudio(frames: frames, frameCount: frameCount)
    }
}

/// Compiles the verified `encoder.mlpackage` once per pinned commit and keeps the result.
struct CoreMLHaasEncoderLoader {
    let package: URL
    let compiledModel: URL

    init(verifiedDirectory: URL, commit: String, compiledModelsRoot: URL) {
        package = verifiedDirectory.appending(path: "Haas-ja-v1.5-int8/encoder.mlpackage", directoryHint: .isDirectory)
        compiledModel = compiledModelsRoot.appending(path: "haas-ja-v1.5-int8-\(commit).mlmodelc", directoryHint: .isDirectory)
    }

    func load() throws -> CoreMLHaasEncoder {
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: compiledModel.path) {
            do {
                let temporary = try MLModel.compileModel(at: package)
                try fileManager.createDirectory(
                    at: compiledModel.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try fileManager.moveItem(at: temporary, to: compiledModel)
            } catch {
                throw CoreMLHaasEncoderError.unavailable(error.localizedDescription)
            }
        }
        do {
            return try CoreMLHaasEncoder(compiledModel: compiledModel)
        } catch {
            // The next attempt compiles again, in case the kept copy is what failed.
            try fileManager.removeItem(at: compiledModel)
            throw error
        }
    }
}
