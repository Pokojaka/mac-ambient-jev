import Testing
@testable import MacAmbientJevHaasASR

struct HaasASRModelTests {
    @Test
    func bundledManifest() throws {
        let manifest = try HaasASRModel.manifest()
        #expect(manifest.repository == "third-intelligence/Haas-ja-v1.5-ONNX")
        #expect(manifest.commit == "c456bae7792f550169e40c6141ce311f112795c7")
        #expect(Set(manifest.files.map(\.name)) == Set([
            "Haas-ja-v1.5-int8/encoder.onnx", "Haas-ja-v1.5-int8/encoder_weights.bin", "Haas-ja-v1.5-int8/decoder_step.onnx",
            "Haas-ja-v1.5-int8/decoder_joint.onnx", "Haas-ja-v1.5-int8/tokenizer.json"
        ]))
        #expect(manifest.files.allSatisfy { $0.byteCount > 0 })
    }
}
