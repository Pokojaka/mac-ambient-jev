import Foundation

public struct ImportedAudio: Sendable, Equatable {
    public let originalURL: URL
}

public enum AudioImporterError: Error, LocalizedError, Equatable {
    case destinationAlreadyExists
    case partialCopyNotRemoved(path: String, copyFailure: String, removalFailure: String)

    public var errorDescription: String? {
        switch self {
        case .destinationAlreadyExists:
            "取り込み先の音声ファイルが既にあります"
        case .partialCopyNotRemoved(let path, let copyFailure, let removalFailure):
            "音声のコピーに失敗しました: \(copyFailure)。作りかけのファイル \(path) も削除できませんでした: \(removalFailure)"
        }
    }
}

public struct AudioImporter: Sendable {
    public init() {}

    public func importFile(_ sourceURL: URL, into sessionURL: URL) throws -> ImportedAudio {
        try importFile(sourceURL, into: sessionURL) { try $0.read(upToCount: $1) }
    }

    /// `readChunk` reads up to the given byte count from the opened source; tests substitute a failing one.
    func importFile(
        _ sourceURL: URL,
        into sessionURL: URL,
        readChunk: (FileHandle, Int) throws -> Data?
    ) throws -> ImportedAudio {
        let audioDirectory = sessionURL.appending(path: "audio", directoryHint: .isDirectory)
        try SessionFileAccess.createDirectory(audioDirectory, relativeTo: sessionURL)

        let fileExtension = sourceURL.pathExtension
        let name = fileExtension.isEmpty ? "original" : "original.\(fileExtension)"
        let destinationURL = audioDirectory.appending(path: name)
        guard try SessionFileAccess.isDirectoryIfPresent(destinationURL, relativeTo: sessionURL) == nil else {
            throw AudioImporterError.destinationAlreadyExists
        }

        // A sandboxed app is granted only the chosen file, not its folder, so the source
        // is opened directly instead of through a pinned parent directory.
        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        let output = try SessionFileAccess.openHandle(destinationURL, relativeTo: sessionURL, writable: true, create: true, exclusive: true)
        do {
            defer { try? output.close() }
            while let data = try readChunk(input, 64 * 1024), !data.isEmpty {
                try output.write(contentsOf: data)
            }
            try output.synchronize()
        } catch {
            do {
                try SessionFileAccess.removeIfPresent(destinationURL, relativeTo: sessionURL)
            } catch let removalError {
                throw AudioImporterError.partialCopyNotRemoved(
                    path: destinationURL.path,
                    copyFailure: error.localizedDescription,
                    removalFailure: removalError.localizedDescription
                )
            }
            throw error
        }
        return ImportedAudio(originalURL: destinationURL)
    }
}
