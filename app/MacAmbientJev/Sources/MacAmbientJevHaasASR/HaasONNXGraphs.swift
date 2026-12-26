import Foundation
import MacAmbientJevONNX

internal final class HaasONNXEncoder: HaasEncoder {
    private static let speakerEmbeddingSize = 192

    private let session: ONNXSession

    init(modelURL: URL, environment: ONNXEnvironment, intraOpThreads: Int) throws {
        let session = try openSession(modelURL, environment: environment, intraOpThreads: intraOpThreads)
        try validateMetadata(
            session,
            context: "encoder",
            inputs: [
                ONNXTensorMetadata(name: "mel", elementType: .float32, shape: [1, 128, -1]),
                ONNXTensorMetadata(name: "speaker_embedding", elementType: .float32, shape: [1, Int64(Self.speakerEmbeddingSize)]),
                ONNXTensorMetadata(name: "speaker_weight", elementType: .float32, shape: [1])
            ],
            outputs: [
                ONNXTensorMetadata(name: "encoded_projected", elementType: .float32, shape: [-1, -1, Int64(HaasEncodedAudio.width)]),
                ONNXTensorMetadata(name: "encoded_length", elementType: .int32, shape: [1])
            ]
        )
        self.session = session
    }

    /// Encodes without a target speaker: the zero `speaker_weight` turns the graph's speaker condition off.
    func encode(_ mel: HaasMelFeatures) throws -> HaasEncodedAudio {
        let outputs = try session.run(
            inputs: [
                (name: "mel", tensor: .float32(shape: [1, 128, Int64(mel.frameCount)], values: mel.values)),
                (name: "speaker_embedding", tensor: .float32(
                    shape: [1, Int64(Self.speakerEmbeddingSize)],
                    values: [Float](repeating: 0, count: Self.speakerEmbeddingSize)
                )),
                (name: "speaker_weight", tensor: .float32(shape: [1], values: [0]))
            ],
            outputNames: ["encoded_projected", "encoded_length"]
        )
        guard case let .float32(shape: shape, values: encoded) = outputs[0],
              case let .int32(shape: [1], values: lengths) = outputs[1],
              shape.count == 3, shape[0] == 1, shape[2] == Int64(HaasEncodedAudio.width),
              lengths[0] >= 0, Int64(lengths[0]) <= shape[1] else {
            throw HaasASRError.unexpectedGraph("encoder returned invalid output shapes, types, or encoded length")
        }
        let frameCount = Int(lengths[0])
        return HaasEncodedAudio(
            frames: Array(encoded.prefix(frameCount * HaasEncodedAudio.width)), frameCount: frameCount
        )
    }
}

internal final class HaasONNXDecoder {
    private let environment: ONNXEnvironment
    private let decoderStep: ONNXSession
    private let decoderJoint: ONNXSession

    init(files: HaasASRModelFiles, environment: ONNXEnvironment, intraOpThreads: Int) throws {
        let encodedWidth = Int64(HaasEncodedAudio.width)
        let stateSize = Int64(HaasDecoderJoint.stateSize)

        let decoderStep = try openSession(files.decoderStep, environment: environment, intraOpThreads: intraOpThreads)
        try validateMetadata(
            decoderStep,
            context: "decoder_step",
            inputs: [
                ONNXTensorMetadata(name: "label", elementType: .int32, shape: [1]),
                ONNXTensorMetadata(name: "decoder_state", elementType: .float32, shape: [1, stateSize]),
                ONNXTensorMetadata(name: "mode", elementType: .int32, shape: [1]),
                ONNXTensorMetadata(name: "encoded_projected", elementType: .float32, shape: [1, encodedWidth])
            ],
            outputs: [
                ONNXTensorMetadata(name: "decoder_projected", elementType: .float32, shape: [1, encodedWidth]),
                ONNXTensorMetadata(name: "next_decoder_state", elementType: .float32, shape: [1, stateSize]),
                ONNXTensorMetadata(name: "token", elementType: .int32, shape: [1]),
                ONNXTensorMetadata(name: "duration", elementType: .int32, shape: [1]),
                ONNXTensorMetadata(name: "label_logits", elementType: .float32, shape: [1, 3073])
            ]
        )
        let decoderJoint = try openSession(files.decoderJoint, environment: environment, intraOpThreads: intraOpThreads)
        try validateMetadata(
            decoderJoint,
            context: "decoder_joint",
            inputs: [
                ONNXTensorMetadata(name: "encoded_projected", elementType: .float32, shape: [1, encodedWidth]),
                ONNXTensorMetadata(name: "decoder_projected", elementType: .float32, shape: [1, encodedWidth])
            ],
            outputs: [
                ONNXTensorMetadata(name: "token", elementType: .int32, shape: [1]),
                ONNXTensorMetadata(name: "duration", elementType: .int32, shape: [1]),
                ONNXTensorMetadata(name: "label_logits", elementType: .float32, shape: [1, 3073])
            ]
        )
        self.environment = environment
        self.decoderStep = decoderStep
        self.decoderJoint = decoderJoint
    }

    func joint(_ encoded: HaasEncodedAudio) throws -> HaasDecoderJoint {
        try HaasDecoderJoint(step: decoderStep, joint: decoderJoint, environment: environment, encoded: encoded)
    }
}

private func openSession(_ url: URL, environment: ONNXEnvironment, intraOpThreads: Int) throws -> ONNXSession {
    try ONNXSession(environment: environment, modelURL: url, intraOpThreads: intraOpThreads, cpuMemoryArenaEnabled: true)
}

private func validateMetadata(
    _ session: ONNXSession,
    context: String,
    inputs: [ONNXTensorMetadata],
    outputs: [ONNXTensorMetadata]
) throws {
    let actualInputs: [ONNXTensorMetadata]
    let actualOutputs: [ONNXTensorMetadata]
    do {
        actualInputs = try session.inputMetadata()
        actualOutputs = try session.outputMetadata()
    } catch {
        throw HaasASRError.unexpectedGraph("\(context) metadata could not be read: \(error)")
    }
    guard actualInputs == inputs else {
        throw HaasASRError.unexpectedGraph("\(context) input metadata mismatch: \(actualInputs)")
    }
    guard actualOutputs == outputs else {
        throw HaasASRError.unexpectedGraph("\(context) output metadata mismatch: \(actualOutputs)")
    }
}
