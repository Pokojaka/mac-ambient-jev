import Foundation

public struct SessionBootstrapper {
    private let fileManager: FileManager

    public init(fileManager: FileManager) {
        self.fileManager = fileManager
    }

    @discardableResult
    public func createSession(
        paths: AppPaths,
        sessionID: UUID,
        source: SessionSource,
        createdAt: Date,
        timeZone: TimeZone
    ) throws -> URL {
        let sessionURL = paths.sessionsRoot.appending(
            path: try SessionFolderName.make(
                createdAt: createdAt, sessionID: sessionID, source: source, timeZone: timeZone
            ),
            directoryHint: .isDirectory
        )
        let manifest = SessionManifest(
            sessionID: sessionID,
            createdAt: createdAt,
            source: source
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601

        try SessionFileAccess.createDirectory(paths.sessionsRoot, relativeTo: paths.sessionsRoot)
        try SessionFileAccess.createExclusiveDirectory(sessionURL, relativeTo: paths.sessionsRoot)
        do {
            try SessionFileAccess.writeAtomically(
                encoder.encode(manifest), to: sessionURL.appending(path: "session.json"), relativeTo: sessionURL
            )
            try SessionAudioStorageStore(layout: SessionLayout(sessionURL: sessionURL))
                .save(.initial(for: source))
            _ = try SessionWriter(sessionURL: sessionURL)
        } catch {
            do {
                try SessionFileAccess.removeIfPresent(sessionURL, relativeTo: paths.sessionsRoot)
            } catch let removalError {
                throw SessionBootstrapError.leftoverFolder(
                    sessionURL: sessionURL, creationError: error, removalError: removalError
                )
            }
            throw error
        }

        return sessionURL
    }
}

public enum SessionBootstrapError: Error, LocalizedError {
    case leftoverFolder(sessionURL: URL, creationError: Error, removalError: Error)

    public var errorDescription: String? {
        switch self {
        case let .leftoverFolder(sessionURL, creationError, removalError):
            "セッションの作成に失敗し、作りかけのフォルダーも削除できませんでした。フォルダー: \(sessionURL.path)。作成エラー: \(creationError.localizedDescription)。削除エラー: \(removalError.localizedDescription)"
        }
    }
}
