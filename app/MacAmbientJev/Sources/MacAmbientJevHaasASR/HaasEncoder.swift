/// Turns mel features into the encoder frames the decoder reads.
public protocol HaasEncoder {
    /// Encodes without a target speaker.
    func encode(_ mel: HaasMelFeatures) throws -> HaasEncodedAudio
}

public struct HaasEncodedAudio {
    /// Frame-major values: `frameCount` rows of `width`.
    let frames: [Float]
    let frameCount: Int
    public static let width = 640

    public init(frames: [Float], frameCount: Int) {
        precondition(frames.count == frameCount * Self.width)
        self.frames = frames
        self.frameCount = frameCount
    }
}

/// Which encoder `HaasASREngine` runs. The decoder always runs in ONNX Runtime on the CPU.
public enum HaasEncoderSource: Sendable {
    /// The pinned ONNX encoder, in ONNX Runtime on the CPU.
    case onnxCPU
    /// An encoder of another runtime, which the engine loads when it prepares.
    case external(HaasExternalEncoder)
}

public struct HaasExternalEncoder: Sendable {
    /// The runtime named in the provenance `engine`, such as `coreml`.
    let runtime: String
    let model: String
    let modelCommit: String
    let configuration: [String: String]
    let load: @Sendable () async throws -> sending any HaasEncoder

    public init(
        runtime: String,
        model: String,
        modelCommit: String,
        configuration: [String: String],
        load: @escaping @Sendable () async throws -> sending any HaasEncoder
    ) {
        self.runtime = runtime
        self.model = model
        self.modelCommit = modelCommit
        self.configuration = configuration
        self.load = load
    }
}
