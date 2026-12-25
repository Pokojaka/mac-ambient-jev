import Foundation
import Testing
@testable import MacAmbientJevHaasASR

private struct GoldenFile: Decodable { let cases: [GoldenCase] }
private struct GoldenCase: Decodable { let ids: [Int]; let expected: String }

private func resource(_ name: String) throws -> Data {
    try Data(contentsOf: #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Resources")))
}

private func tokenizerJSON(_ pieces: [[Any]]) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["pieces": pieces])
}

struct HaasTokenizerTests {
    @Test
    func matchesReferenceGolden() throws {
        let golden = try JSONDecoder().decode(GoldenFile.self, from: resource("haas_tokenizer_golden"))
        #expect(golden.cases.count == 3580)
        let tokenizer = try HaasTokenizer(json: resource("haas_tokenizer"))
        for item in golden.cases {
            #expect(tokenizer.decode(item.ids).utf8.elementsEqual(item.expected.utf8), "ids \(item.ids)")
        }
    }

    @Test
    func rejectsTruncatedTokenizer() throws {
        let json = try resource("haas_tokenizer")
        #expect(throws: HaasASRError.self) { try HaasTokenizer(json: Data(json.dropLast(2))) }
    }

    @Test
    func rejectsWrongPieceCount() throws {
        let json = try tokenizerJSON([["a", 0.0, "normal"]])
        #expect(throws: HaasASRError.invalidTokenizer("expected 3072 pieces, found 1")) {
            try HaasTokenizer(json: json)
        }
    }

    @Test(arguments: [
        ("<0xZZ>", "byte", "invalid byte piece <0xZZ>"),
        ("<s>", "control", "unsupported piece kind control")
    ])
    func rejectsUnsupportedPiece(_ text: String, _ kind: String, _ reason: String) throws {
        var pieces = [[Any]](repeating: ["a", 0.0, "normal"], count: 3071)
        pieces.append([text, 0.0, kind])
        let json = try tokenizerJSON(pieces)
        #expect(throws: HaasASRError.invalidTokenizer(reason)) { try HaasTokenizer(json: json) }
    }

    @Test(arguments: [
        ([UInt8](arrayLiteral: 0xe2, 0x82), "��"),
        ([UInt8](arrayLiteral: 0xf0, 0x9f), "��"),
        ([UInt8](arrayLiteral: 0xed, 0xa0, 0x80), "���"),
        ([UInt8](arrayLiteral: 0xc0, 0xaf), "��"),
        ([UInt8](arrayLiteral: 0xf4, 0x90, 0x80, 0x80), "����")
    ])
    func invalidByteRunsConsumeOneBytePerReplacement(_ bytes: [UInt8], _ expected: String) throws {
        let actual = try HaasTokenizer(json: resource("haas_tokenizer")).decode(bytes.map { Int($0) + 1 })
        #expect(actual.utf8.elementsEqual(expected.utf8))
    }
}
