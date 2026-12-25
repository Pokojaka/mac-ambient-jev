import Foundation

/// Decodes token IDs with the pieces of the model's `tokenizer.json`: "▁" is a space, a run of byte pieces is
/// UTF-8, and spaces before punctuation and at both ends are dropped.
struct HaasTokenizer {
    private enum Piece {
        case text(String)
        case byte(UInt8)
        case unknown
    }

    private struct File: Decodable {
        struct Entry: Decodable {
            let text: String
            let kind: String

            init(from decoder: any Decoder) throws {
                var fields = try decoder.unkeyedContainer()
                text = try fields.decode(String.self)
                _ = try fields.decode(Double.self)
                kind = try fields.decode(String.self)
            }
        }

        let pieces: [Entry]
    }

    private static let pieceCount = 3072
    private static let unknownText = " ⁇ "
    /// `punctuation` in the model's `config.json`.
    private static let punctuation = Set("!\"#%&,./:?‐’“”、。".unicodeScalars)

    private let pieces: [Piece]

    init(json: Data) throws {
        let file: File
        do {
            file = try JSONDecoder().decode(File.self, from: json)
        } catch {
            throw HaasASRError.invalidTokenizer("tokenizer.json could not be decoded: \(error)")
        }
        guard file.pieces.count == Self.pieceCount else {
            throw HaasASRError.invalidTokenizer("expected \(Self.pieceCount) pieces, found \(file.pieces.count)")
        }
        pieces = try file.pieces.map { entry in
            switch entry.kind {
            case "normal": return .text(entry.text.replacingOccurrences(of: "▁", with: " "))
            case "unknown": return .unknown
            case "byte":
                guard entry.text.utf8.count == 6, entry.text.hasPrefix("<0x"), entry.text.hasSuffix(">"),
                      let byte = UInt8(entry.text.dropFirst(3).dropLast(), radix: 16) else {
                    throw HaasASRError.invalidTokenizer("invalid byte piece \(entry.text)")
                }
                return .byte(byte)
            default: throw HaasASRError.invalidTokenizer("unsupported piece kind \(entry.kind)")
            }
        }
    }

    func decode(_ ids: [Int]) -> String {
        var text = "", bytes: [UInt8] = []
        for id in ids {
            precondition(pieces.indices.contains(id), "token ID must be in 0..<\(Self.pieceCount)")
            if case let .byte(byte) = pieces[id] {
                bytes.append(byte)
                continue
            }
            text += Self.decodeUTF8(bytes)
            bytes.removeAll(keepingCapacity: true)
            switch pieces[id] {
            case let .text(piece): text += piece
            case .unknown: text += Self.unknownText
            case .byte: preconditionFailure("byte pieces are handled above")
            }
        }
        text += Self.decodeUTF8(bytes)
        return Self.removingUnwrittenSpaces(text)
    }

    private static func removingUnwrittenSpaces(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var kept = scalars.indices.filter { index in
            !(isSpace(scalars[index]) && index + 1 < scalars.count && punctuation.contains(scalars[index + 1]))
        }.map { scalars[$0] }[...]
        kept = kept.drop(while: isSpace)
        while let last = kept.last, isSpace(last) { kept.removeLast() }
        var result = String.UnicodeScalarView()
        result.append(contentsOf: kept)
        return String(result)
    }

    /// The scalars Python's `str.isspace` accepts, as the reference decoder uses.
    private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || (0x1c...0x1f).contains(scalar.value)
    }

    /// UTF-8 with one U+FFFD for each byte that does not start a valid scalar.
    private static func decodeUTF8(_ bytes: [UInt8]) -> String {
        var output = "", index = 0
        while index < bytes.count {
            let length: Int
            switch bytes[index] {
            case 0x00...0x7f: length = 1
            case 0xc2...0xdf: length = 2
            case 0xe0...0xef: length = 3
            case 0xf0...0xf4: length = 4
            default: output.append("\u{fffd}"); index += 1; continue
            }
            if index + length <= bytes.count,
               let scalar = String(bytes: bytes[index..<(index + length)], encoding: .utf8) {
                output += scalar
                index += length
            } else {
                output.append("\u{fffd}")
                index += 1
            }
        }
        return output
    }
}
