/// The joint network's greedy choice at one encoder frame.
struct TDTPrediction: Equatable {
    let token: Int
    /// Encoder frames the model predicts to advance.
    let duration: Int
}

/// The prediction network and the joint. `State` is the prediction network's state after the last
/// emitted token; it changes only when a token is emitted.
protocol TDTJoint {
    associatedtype State
    /// Starts the prediction network with the blank token and predicts at `frame`.
    func start(frame: Int) throws -> (state: State, prediction: TDTPrediction)
    /// Predicts at `frame` without changing `state`.
    func predict(frame: Int, state: State) throws -> TDTPrediction
    /// Advances the prediction network with `token` and predicts at `frame`.
    func emit(_ token: Int, frame: Int, state: State) throws -> (state: State, prediction: TDTPrediction)
}

/// A token advances by its predicted duration. A blank always advances one frame: the model can predict
/// blanks longer than the gap to the next token, and skipping that token's frames can leave the rest of
/// the speech blank.
enum TDTGreedyDecoder {
    static let blank = 3072
    static let maxSymbolsPerFrame = 10

    static func decode<Joint: TDTJoint>(frameCount: Int, joint: Joint) throws -> [Int] {
        precondition(frameCount >= 0)
        guard frameCount > 0 else { return [] }
        var frame = 0
        var (state, prediction) = try joint.start(frame: frame)
        var lastTokenFrame = -1
        var tokensAtFrame = 0
        var tokens: [Int] = []

        while true {
            if prediction.token == blank {
                frame += 1
                guard frame < frameCount else { return tokens }
                prediction = try joint.predict(frame: frame, state: state)
                continue
            }
            tokens.append(prediction.token)
            tokensAtFrame = frame == lastTokenFrame ? tokensAtFrame + 1 : 1
            lastTokenFrame = frame
            frame += prediction.duration
            if tokensAtFrame >= maxSymbolsPerFrame && frame == lastTokenFrame {
                frame += 1
            }
            guard frame < frameCount else { return tokens }
            (state, prediction) = try joint.emit(prediction.token, frame: frame, state: state)
        }
    }
}
