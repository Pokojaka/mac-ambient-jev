import Foundation
import MacAmbientJevCore
import MacAmbientJevHaasASR

/// Fetches the configured ASR files that are missing or have the wrong size. Files with the pinned size are
/// not hashed here; `PortableModelPreparationService` verifies every file before loading.
public enum PortableModelDownloads {
    public static func fetchMissing(
        configuration: PortableProcessingConfiguration,
        transport: any ModelDownloadTransport,
        onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void
    ) async throws {
        let directory = configuration.haasModelDirectory
        let entry = try HaasASRModel.manifest()
        guard try !isPresent(entry, in: directory) else { return }
        do {
            try SessionFileAccess.createDirectory(directory, relativeTo: directory)
        } catch {
            throw ModelDownloadError.diskWrite(file: directory.path, reason: error.localizedDescription)
        }
        try await ModelFetcher.fetch(into: directory, entry: entry, transport: transport, progress: onProgress)
    }

    /// Every file is a regular file of the pinned size.
    private static func isPresent(_ entry: ModelManifestEntry, in directory: URL) throws -> Bool {
        var allPresent = true
        for file in entry.files {
            let url = directory.appending(path: file.name, directoryHint: .notDirectory)
            do {
                guard let isDirectory = try SessionFileAccess.isDirectoryIfPresent(url, relativeTo: directory) else {
                    allPresent = false
                    continue
                }
                if isDirectory {
                    throw ModelDownloadError.diskWrite(file: url.path, reason: "ダウンロード先は通常ファイルではありません")
                }
                if Int64(try SessionFileAccess.fileSize(url, relativeTo: directory)) != file.byteCount {
                    allPresent = false
                }
            } catch let error as ModelDownloadError {
                throw error
            } catch {
                throw ModelDownloadError.diskWrite(file: url.path, reason: error.localizedDescription)
            }
        }
        return allPresent
    }
}
