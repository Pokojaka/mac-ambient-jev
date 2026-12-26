import MacAmbientJevHaasASR
import Testing
@testable import MacAmbientJevRuntime

@Test
func melRowsArePaddedToTheWindowOneBinAtATime() {
    let mel = HaasMelFeatures(
        values: (0..<HaasMelFeatures.bins).flatMap { [Float($0) + 0.25, Float($0) + 0.5] }, frameCount: 2
    )
    let padded = CoreMLHaasEncoder.padded(mel, window: 4)
    #expect(padded.count == HaasMelFeatures.bins * 4)
    #expect(Array(padded[0..<4]) == [0.25, 0.5, 0, 0])
    #expect(Array(padded[508..<512]) == [127.25, 127.5, 0, 0])
}

@Test
func theLongestWindowHoldsTheLongestInput() {
    // 30 seconds at one mel frame per 10 ms, plus the frame at the end.
    #expect(CoreMLHaasEncoder.windows.last! >= 3_001)
    #expect(CoreMLHaasEncoder.windows == CoreMLHaasEncoder.windows.sorted())
}
