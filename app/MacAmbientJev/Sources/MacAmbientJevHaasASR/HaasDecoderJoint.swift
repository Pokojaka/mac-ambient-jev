import MacAmbientJevONNX

internal struct HaasDecoderJoint: TDTJoint {
    struct State {
        let decoderState: ONNXValue
        let decoderProjected: ONNXValue
    }

    static let stateSize = 48_640
    /// `mode` index of the verbatim style, which keeps fillers and restarts in the text.
    private static let verbatimMode: Int32 = 0

    private let step: ONNXSession
    private let joint: ONNXSession
    private let environment: ONNXEnvironment
    private let encoded: HaasEncodedAudio
    private let mode: ONNXValue

    init(step: ONNXSession, joint: ONNXSession, environment: ONNXEnvironment, encoded: HaasEncodedAudio) throws {
        self.step = step
        self.joint = joint
        self.environment = environment
        self.encoded = encoded
        self.mode = try ONNXValue(environment: environment, tensor: .int32(shape: [1], values: [Self.verbatimMode]))
    }

    func start(frame: Int) throws -> (state: State, prediction: TDTPrediction) {
        let zeros = try ONNXValue(environment: environment, tensor: .float32(
            shape: [1, Int64(Self.stateSize)], values: [Float](repeating: 0, count: Self.stateSize)
        ))
        return try runStep(token: TDTGreedyDecoder.blank, frame: frame, decoderState: zeros)
    }

    func predict(frame: Int, state: State) throws -> TDTPrediction {
        let outputs = try joint.runValues(
            inputs: [
                (name: "encoded_projected", value: try frameValue(frame)),
                (name: "decoder_projected", value: state.decoderProjected)
            ],
            outputNames: ["token", "duration"]
        )
        return try prediction(token: outputs[0], duration: outputs[1])
    }

    func emit(_ token: Int, frame: Int, state: State) throws -> (state: State, prediction: TDTPrediction) {
        try runStep(token: token, frame: frame, decoderState: state.decoderState)
    }

    private func runStep(
        token: Int, frame: Int, decoderState: ONNXValue
    ) throws -> (state: State, prediction: TDTPrediction) {
        let label = try ONNXValue(environment: environment, tensor: .int32(shape: [1], values: [Int32(token)]))
        let outputs = try step.runValues(
            inputs: [
                (name: "label", value: label),
                (name: "decoder_state", value: decoderState),
                (name: "mode", value: mode),
                (name: "encoded_projected", value: try frameValue(frame))
            ],
            outputNames: ["next_decoder_state", "decoder_projected", "token", "duration"]
        )
        return (
            State(decoderState: outputs[0], decoderProjected: outputs[1]),
            try prediction(token: outputs[2], duration: outputs[3])
        )
    }

    private func frameValue(_ frame: Int) throws -> ONNXValue {
        let offset = frame * HaasEncodedAudio.width
        return try ONNXValue(environment: environment, tensor: .float32(
            shape: [1, Int64(HaasEncodedAudio.width)],
            values: Array(encoded.frames[offset..<(offset + HaasEncodedAudio.width)])
        ))
    }

    /// The graphs return a duration index; index `n` advances `n` frames.
    private func prediction(token: ONNXValue, duration: ONNXValue) throws -> TDTPrediction {
        guard case let .int32(shape: [1], values: tokens) = try token.tensor(),
              case let .int32(shape: [1], values: durations) = try duration.tensor(),
              (0...TDTGreedyDecoder.blank).contains(Int(tokens[0])), (0...4).contains(durations[0]) else {
            throw HaasASRError.unexpectedGraph("decoder returned an invalid token or duration")
        }
        return TDTPrediction(token: Int(tokens[0]), duration: Int(durations[0]))
    }
}
