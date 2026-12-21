import Foundation
import MacAmbientJevCore

enum ReadSessionsError: Error, LocalizedError, Equatable {
    case usage(String)
    case rootMissing(String)
    case unreadableSession(String)
    case transcriptUnavailable(sessionID: String, state: String, detail: String?)

    var errorDescription: String? {
        switch self {
        case .usage(let message):
            "\(message)\n\(ReadSessionsCommand.usage)"
        case .rootMissing(let path):
            "セッションの保存先がありません: \(path)"
        case .unreadableSession(let reason):
            "セッションを読めません: \(reason)"
        case .transcriptUnavailable(let sessionID, let state, let detail):
            "セッション \(sessionID) の文字起こしは完了していないため出力しません（state: \(state)）"
                + (detail.map { "。\($0)" } ?? "")
        }
    }

    var exitCode: Int32 {
        if case .usage = self { return 2 }
        return 1
    }
}

/// A read-only view of the saved sessions: it never writes, takes no lock, runs no recovery and
/// starts no processing.
enum ReadSessionsCommand {
    static let usage = """
    使い方:
      MacAmbientJevReadSessions sessions [--root DIRECTORY]
      MacAmbientJevReadSessions transcript SESSION-ID [--root DIRECTORY]
    """

    private enum Request {
        case sessions
        case transcript(UUID)
    }

    /// The JSON for stdout.
    static func run(arguments: [String]) throws -> Data {
        let (request, rootPath) = try parse(arguments)
        let root = try resolveRoot(rootPath)
        let catalog = SavedSessionCatalog(fileManager: .default, logAccess: .lockFree)
        switch request {
        case .sessions:
            let sessions = try catalog.mapSessions(sessionsRoot: root, SessionEntry.init)
            return try encode(SessionsOutput(sessions: sessions))
        case .transcript(let sessionID):
            let transcript = try catalog.transcript(sessionsRoot: root, sessionID: sessionID)
            let report = SessionStateReport(transcript)
            guard report.state.hasFinalTranscript else {
                throw ReadSessionsError.transcriptUnavailable(
                    sessionID: wireSessionID(sessionID), state: report.state.rawValue, detail: report.detail
                )
            }
            return try encode(TranscriptOutput(sessionID: sessionID, state: report.state, rows: transcript.rows))
        }
    }

    private static func parse(_ arguments: [String]) throws -> (Request, String?) {
        guard let command = arguments.first else {
            throw ReadSessionsError.usage("コマンドがありません。")
        }
        var rest = Array(arguments.dropFirst())
        var rootPath: String?
        var positional: [String] = []
        while !rest.isEmpty {
            let argument = rest.removeFirst()
            if argument == "--root" {
                guard rootPath == nil else { throw ReadSessionsError.usage("--root が重複しています。") }
                guard let value = rest.first, !value.hasPrefix("--") else {
                    throw ReadSessionsError.usage("--root には保存先のフォルダーが必要です。")
                }
                guard !value.isEmpty else { throw ReadSessionsError.usage("--root に空の文字列は指定できません。") }
                rootPath = rest.removeFirst()
            } else if argument.hasPrefix("--") {
                throw ReadSessionsError.usage("不明なオプションです: \(argument)")
            } else {
                positional.append(argument)
            }
        }
        switch command {
        case "sessions":
            guard positional.isEmpty else {
                throw ReadSessionsError.usage("sessions は引数を取りません: \(positional.joined(separator: " "))")
            }
            return (.sessions, rootPath)
        case "transcript":
            guard positional.count == 1 else {
                throw ReadSessionsError.usage("transcript にはセッション ID をちょうど 1 つ指定します。")
            }
            guard let sessionID = UUID(uuidString: positional[0]) else {
                throw ReadSessionsError.usage("セッション ID は UUID で指定します: \(positional[0])")
            }
            return (.transcript(sessionID), rootPath)
        default:
            throw ReadSessionsError.usage("不明なコマンドです: \(command)")
        }
    }

    /// `--root`, or the folder the installed app writes to. Nothing is created: a missing folder is an error.
    private static func resolveRoot(_ path: String?) throws -> URL {
        let root = try path.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? AppPaths.systemDefault(fileManager: .default).installedAppSessionsRoot
        // A file, a symlink or any other non-folder root throws; only an absent root returns nil.
        guard try SessionFileAccess.isDirectoryIfPresent(root, relativeTo: root) == true else {
            throw ReadSessionsError.rootMissing(root.path)
        }
        return root
    }

    private static func encode<Output: Encodable>(_ output: Output) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(output)
    }
}

@main
struct ReadSessionsMain {
    static func main() {
        do {
            var output = try ReadSessionsCommand.run(arguments: Array(CommandLine.arguments.dropFirst()))
            output.append(0x0A)
            FileHandle.standardOutput.write(output)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit((error as? ReadSessionsError)?.exitCode ?? 1)
        }
    }
}
