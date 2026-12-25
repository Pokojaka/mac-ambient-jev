import Foundation
import MacAmbientJevHaasASR

/// Where `models.prepare` expects the pinned model assets, derived from the bundled manifests and pins.
/// The downloaded model path uses the bundled Haas manifest; no environment settings are read.
public struct PortableInstalledModelLayout: Sendable, Equatable {
    /// What a missing or corrupt bundled model tells the user: the installation is broken.
    public static let bundledModelGuidance = "アプリの zip を展開し直してください"

    /// Read-only models shipped with the app: Silero VAD and the clause tagger.
    public let bundledRoot: URL
    /// Model `models.prepare` downloads: Haas ASR.
    public let downloadedRoot: URL

    public init(bundledRoot: URL, downloadedRoot: URL) {
        self.bundledRoot = bundledRoot
        self.downloadedRoot = downloadedRoot
    }

    /// `silero/<commit>/silero_vad_16k_op15.onnx`
    public var sileroModelURL: URL {
        bundledRoot
            .appending(path: "silero", directoryHint: .isDirectory)
            .appending(path: SileroVADModel.revision, directoryHint: .isDirectory)
            .appending(path: SileroVADModel.filename, directoryHint: .notDirectory)
    }

    /// `haas-ja-v1.5-onnx-int8-<commit>`, the directory fetched under `downloadedRoot`.
    public func haasDirectory() throws -> URL {
        let manifest = try HaasASRModel.manifest()
        return downloadedRoot.appending(path: "haas-ja-v1.5-onnx-int8-\(manifest.commit)", directoryHint: .isDirectory)
    }

    /// `clause-tagger/<Hugging Face commit>/clause-tagger-onnx`
    public func clauseTaggerDirectory() throws -> URL {
        let source = try ClauseTaggerManifest.bundled().source
        return bundledRoot
            .appending(path: "clause-tagger", directoryHint: .isDirectory)
            .appending(path: source.commit, directoryHint: .isDirectory)
            .appending(path: "clause-tagger-onnx", directoryHint: .isDirectory)
    }
}

extension PortableProcessingConfiguration {
    /// The configuration of an installed model profile. The clause tagger is included exactly when `withDecisions`.
    /// Threads are validated by the same rule as `resolve`; the paths are not checked here, `PortableModelPreparationService` does.
    public static func installed(
        layout: PortableInstalledModelLayout,
        threads: Int,
        logicalCPUCount: Int,
        withDecisions: Bool
    ) throws -> PortableProcessingConfiguration {
        PortableProcessingConfiguration(
            sileroModelURL: layout.sileroModelURL,
            haasModelDirectory: try layout.haasDirectory(),
            clauseTaggerModelDirectory: withDecisions ? try layout.clauseTaggerDirectory() : nil,
            threads: try validatedThreads(threads, logicalCPUCount: logicalCPUCount),
            sileroGuidance: PortableInstalledModelLayout.bundledModelGuidance,
            clauseTaggerGuidance: PortableInstalledModelLayout.bundledModelGuidance
        )
    }
}
