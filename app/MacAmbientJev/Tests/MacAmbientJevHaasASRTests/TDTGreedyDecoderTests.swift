import Testing
@testable import MacAmbientJevHaasASR

private struct Call: Equatable {
    enum Kind: Equatable { case start, predict, emit(Int) }
    let kind: Kind
    let frame: Int
    /// The tokens the prediction network had seen before this call.
    let emitted: [Int]
}

private struct ScriptKey: Hashable {
    let frame: Int
    let previousToken: Int
}

private enum ScriptError: Error { case missing }

/// Answers with the scripted prediction for a frame and the last emitted token. The state is the emitted tokens.
private final class ScriptedJoint: TDTJoint {
    private let script: [ScriptKey: TDTPrediction]
    private(set) var calls: [Call] = []

    init(_ script: [ScriptKey: TDTPrediction]) { self.script = script }

    func start(frame: Int) throws -> (state: [Int], prediction: TDTPrediction) {
        calls.append(Call(kind: .start, frame: frame, emitted: []))
        return ([], try answer(frame, []))
    }

    func predict(frame: Int, state: [Int]) throws -> TDTPrediction {
        calls.append(Call(kind: .predict, frame: frame, emitted: state))
        return try answer(frame, state)
    }

    func emit(_ token: Int, frame: Int, state: [Int]) throws -> (state: [Int], prediction: TDTPrediction) {
        calls.append(Call(kind: .emit(token), frame: frame, emitted: state))
        return (state + [token], try answer(frame, state + [token]))
    }

    private func answer(_ frame: Int, _ emitted: [Int]) throws -> TDTPrediction {
        guard let prediction = script[ScriptKey(frame: frame, previousToken: emitted.last ?? blank)] else {
            throw ScriptError.missing
        }
        return prediction
    }
}

private let blank = TDTGreedyDecoder.blank

struct TDTGreedyDecoderTests {
    @Test
    func noFramesRunNothing() throws {
        let joint = ScriptedJoint([:])
        #expect(try TDTGreedyDecoder.decode(frameCount: 0, joint: joint).isEmpty)
        #expect(joint.calls.isEmpty)
    }

    @Test(arguments: 0...4)
    func aBlankAdvancesOneFrameWhateverItsDuration(_ duration: Int) throws {
        let joint = ScriptedJoint(Dictionary(uniqueKeysWithValues: (0..<5).map {
            (ScriptKey(frame: $0, previousToken: blank), TDTPrediction(token: blank, duration: duration))
        }))
        #expect(try TDTGreedyDecoder.decode(frameCount: 5, joint: joint).isEmpty)
        #expect(joint.calls.map(\.frame) == [0, 1, 2, 3, 4])
    }

    @Test(arguments: 1...3)
    func aTokenOnOneFrameInsideALongBlankIsKept(_ tokenFrame: Int) throws {
        // Every frame but one predicts a four-frame blank. After the token, its duration of 3 applies.
        var script: [ScriptKey: TDTPrediction] = [:]
        for frame in 0..<10 {
            script[ScriptKey(frame: frame, previousToken: blank)] = TDTPrediction(token: blank, duration: 4)
            script[ScriptKey(frame: frame, previousToken: 42)] = TDTPrediction(token: blank, duration: 4)
        }
        script[ScriptKey(frame: tokenFrame, previousToken: blank)] = TDTPrediction(token: 42, duration: 3)
        let joint = ScriptedJoint(script)
        #expect(try TDTGreedyDecoder.decode(frameCount: 10, joint: joint) == [42])
        #expect(joint.calls.map(\.frame) == Array(0...tokenFrame) + Array((tokenFrame + 3)..<10))
    }

    @Test(arguments: [0, 1])
    func tenEmissionsRespectDurationAdvanceAtFrameCap(_ tenthDuration: Int) throws {
        var script: [ScriptKey: TDTPrediction] = [:]
        var previous = blank
        for token in 1...20 {
            script[ScriptKey(frame: token <= 10 ? 0 : 1, previousToken: previous)] =
                TDTPrediction(token: token, duration: token == 10 ? tenthDuration : 0)
            previous = token
        }
        let joint = ScriptedJoint(script)
        #expect(try TDTGreedyDecoder.decode(frameCount: 2, joint: joint) == Array(1...20))
        #expect(joint.calls.map(\.frame) == Array(repeating: 0, count: 10) + Array(repeating: 1, count: 10))
    }

    @Test
    func tokenIsKeptWhenItsDurationPassesTheEnd() throws {
        let joint = ScriptedJoint([
            ScriptKey(frame: 0, previousToken: blank): TDTPrediction(token: 42, duration: 4)
        ])
        #expect(try TDTGreedyDecoder.decode(frameCount: 2, joint: joint) == [42])
        #expect(joint.calls.count == 1)
    }

    @Test
    func blankKeepsThePredictionStateAndEmissionAdvancesIt() throws {
        let joint = ScriptedJoint([
            ScriptKey(frame: 0, previousToken: blank): TDTPrediction(token: 7, duration: 1),
            ScriptKey(frame: 1, previousToken: 7): TDTPrediction(token: blank, duration: 2),
            ScriptKey(frame: 2, previousToken: 7): TDTPrediction(token: blank, duration: 1),
            ScriptKey(frame: 3, previousToken: 7): TDTPrediction(token: 8, duration: 0),
            ScriptKey(frame: 3, previousToken: 8): TDTPrediction(token: blank, duration: 1)
        ])
        #expect(try TDTGreedyDecoder.decode(frameCount: 4, joint: joint) == [7, 8])
        #expect(joint.calls == [
            Call(kind: .start, frame: 0, emitted: []),
            Call(kind: .emit(7), frame: 1, emitted: []),
            Call(kind: .predict, frame: 2, emitted: [7]),
            Call(kind: .predict, frame: 3, emitted: [7]),
            Call(kind: .emit(8), frame: 3, emitted: [7])
        ])
    }

    @Test
    func emissionCountRestartsAtANewFrame() throws {
        var script: [ScriptKey: TDTPrediction] = [:]
        var previous = blank
        for token in 1...13 {
            // Nine tokens at frame 0, then four at frame 1: neither frame reaches the cap.
            script[ScriptKey(frame: token <= 9 ? 0 : 1, previousToken: previous)] =
                TDTPrediction(token: token, duration: token == 9 || token == 13 ? 1 : 0)
            previous = token
        }
        let joint = ScriptedJoint(script)
        #expect(try TDTGreedyDecoder.decode(frameCount: 2, joint: joint) == Array(1...13))
        #expect(joint.calls.map(\.frame) == Array(repeating: 0, count: 9) + Array(repeating: 1, count: 4))
    }
}
