import Foundation

/// Where the Mac computes the speech recognition encoder. The decoder always runs on the CPU.
public enum MacASRCompute: Sendable, CaseIterable {
    case cpu
    case gpu

    /// The models this choice needs. The GPU encoder is an addition: the decoder and tokenizer come from `.asr`.
    public var models: [MacModel] {
        switch self {
        case .cpu: [.asr, .vad]
        case .gpu: [.asr, .asrGPUEncoder, .vad]
        }
    }
}

/// The Mac app downloads these models; their model providers own the pins.
public enum MacModel: String, CaseIterable, Sendable {
    case asr
    case asrGPUEncoder = "asr_gpu_encoder"
    case vad

    public var displayName: String {
        switch self {
        case .asr: "音声認識"
        case .asrGPUEncoder: "音声認識（GPU用）"
        case .vad: "発話区間検出"
        }
    }
}

public enum MacModelState: Equatable, Sendable {
    case idle
    case downloading
    /// Hashing the files or loading the model.
    case verifying
    case ready
    case failed(String)
}

/// What the Settings screen and the live and processing gates read about the model directories.
public struct ModelPreparationStatus: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case downloading
        case loading
        case ready
        case failed(String)
    }

    public var models: [MacModel: MacModelState]
    public var bytesDone: Int64
    public var bytesTotal: Int64

    public static func initial(models: [MacModel]) -> ModelPreparationStatus {
        ModelPreparationStatus(
            models: Dictionary(uniqueKeysWithValues: models.map { ($0, MacModelState.idle) }),
            bytesDone: 0,
            bytesTotal: 0
        )
    }

    /// The models being prepared, in display order.
    public var requiredModels: [MacModel] { MacModel.allCases.filter { models[$0] != nil } }

    /// Shown while recording and queued work wait for the models.
    public static let waitingForModelsText = "モデルの取得後に文字起こしします"

    public func state(_ model: MacModel) -> MacModelState { models[model]! }

    public var phase: Phase {
        let states = requiredModels.map(state)
        for case let .failed(reason) in states { return .failed(reason) }
        if states.contains(.downloading) { return .downloading }
        if states.contains(.verifying) { return .loading }
        if states.allSatisfy({ $0 == .ready }) { return .ready }
        return .idle
    }
}
