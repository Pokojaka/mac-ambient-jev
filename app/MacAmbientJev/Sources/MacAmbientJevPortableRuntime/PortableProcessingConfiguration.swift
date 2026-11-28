import Foundation

public enum PortableProcessingConfigurationError: Error, LocalizedError, Equatable {
    case invalidEnvironment(key: String, reason: String)
    case invalidThreads(reason: String)

    public var errorDescription: String? {
        switch self {
        case let .invalidEnvironment(key, reason):
            return "環境変数 \(key) が不正です: \(reason)"
        case let .invalidThreads(reason):
            return "--threads が不正です: \(reason)"
        }
    }
}

/// The typed inputs of one portable processing run. Resolving them reads no model; `PortableSessionEngineBundle` loads.
public struct PortableProcessingConfiguration: Sendable, Equatable {
    public static let sileroModelKey = "MAC_AMBIENT_JEV_SILERO_MODEL"
    public static let haasModelDirectoryKey = "HAAS_ASR_ONNX_MODEL_DIRECTORY"
    public static let clauseTaggerDirectoryKey = "MAC_AMBIENT_JEV_CLAUSE_TAGGER_MODEL_DIRECTORY"
    public static let maximumThreads = 4

    public let sileroModelURL: URL
    public let haasModelDirectory: URL
    /// Non-nil exactly when decisions are requested.
    public let clauseTaggerModelDirectory: URL?
    /// Threads for ASR and the clause tagger. The VAD always uses one.
    public let threads: Int
    /// What a missing or invalid Silero file tells the user to do.
    public let sileroGuidance: String
    /// What a missing or invalid clause tagger asset tells the user to do.
    public let clauseTaggerGuidance: String

    public init(
        sileroModelURL: URL,
        haasModelDirectory: URL,
        clauseTaggerModelDirectory: URL?,
        threads: Int,
        sileroGuidance: String,
        clauseTaggerGuidance: String
    ) {
        self.sileroModelURL = sileroModelURL
        self.haasModelDirectory = haasModelDirectory
        self.clauseTaggerModelDirectory = clauseTaggerModelDirectory
        self.threads = threads
        self.sileroGuidance = sileroGuidance
        self.clauseTaggerGuidance = clauseTaggerGuidance
    }

    /// `threads` is the `--threads` value; `nil` means the flag was absent. The clause tagger variable is read only when
    /// `withDecisions` is true. Each path must be absolute and name an existing file (Silero) or directory.
    public static func resolve(
        environment: [String: String],
        threads: Int?,
        logicalCPUCount: Int,
        withDecisions: Bool
    ) throws -> PortableProcessingConfiguration {
        let threads = try validatedThreads(threads, logicalCPUCount: logicalCPUCount)
        let sileroModelURL = try existingPath(environment, key: sileroModelKey, isDirectory: false)
        let haasModelDirectory = try existingPath(environment, key: haasModelDirectoryKey, isDirectory: true)
        let clauseTaggerModelDirectory = withDecisions
            ? try existingPath(environment, key: clauseTaggerDirectoryKey, isDirectory: true)
            : nil
        return PortableProcessingConfiguration(
            sileroModelURL: sileroModelURL,
            haasModelDirectory: haasModelDirectory,
            clauseTaggerModelDirectory: clauseTaggerModelDirectory,
            threads: threads,
            sileroGuidance: "python3 scripts/fetch_silero_vad.py を実行し、出力されたファイルを \(sileroModelKey) の指す場所に置く",
            clauseTaggerGuidance: "python3 scripts/fetch_clause_tagger.py --format onnx を実行し、出力されたディレクトリの内容を \(clauseTaggerDirectoryKey) の指す場所に置く"
        )
    }

    static func validatedThreads(_ threads: Int?, logicalCPUCount: Int) throws -> Int {
        guard let threads else {
            throw PortableProcessingConfigurationError.invalidThreads(reason: "必須です")
        }
        let upperBound = min(maximumThreads, logicalCPUCount)
        guard threads >= 1, threads <= upperBound else {
            throw PortableProcessingConfigurationError.invalidThreads(
                reason: "1 から \(upperBound) の整数を指定してください（指定: \(threads)）"
            )
        }
        return threads
    }

    private static func existingPath(_ environment: [String: String], key: String, isDirectory: Bool) throws -> URL {
        guard let path = environment[key] else {
            throw PortableProcessingConfigurationError.invalidEnvironment(key: key, reason: "必須です")
        }
        guard !path.isEmpty else {
            throw PortableProcessingConfigurationError.invalidEnvironment(key: key, reason: "空にできません")
        }
        guard (path as NSString).isAbsolutePath else {
            throw PortableProcessingConfigurationError.invalidEnvironment(key: key, reason: "絶対パスを指定してください（指定: \(path)）")
        }
        var isDirectoryFlag: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectoryFlag) else {
            throw PortableProcessingConfigurationError.invalidEnvironment(key: key, reason: "存在しません: \(path)")
        }
        guard isDirectoryFlag.boolValue == isDirectory else {
            throw PortableProcessingConfigurationError.invalidEnvironment(
                key: key, reason: isDirectory ? "ディレクトリではありません: \(path)" : "ファイルではありません: \(path)"
            )
        }
        return URL(fileURLWithPath: path, isDirectory: isDirectory)
    }
}
