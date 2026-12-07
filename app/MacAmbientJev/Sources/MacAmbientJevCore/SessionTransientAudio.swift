import Foundation

/// Audio files that exist only while one session processing or compaction runs. The processing
/// that creates them removes them on every outcome; launch maintenance removes what a killed
/// process left. Recording PCM is never transient: it stays authoritative until the FLAC
/// state is persisted.
public enum SessionTransientAudio {
    public static func urls(layout: SessionLayout, source: SessionSource) -> [URL] {
        var urls = [layout.recordingFLACPartialURL]
        if case .imported = source {
            urls.append(layout.processingDirectory)
        }
        return urls
    }

    public static func isPresent(layout: SessionLayout, source: SessionSource) throws -> Bool {
        for url in urls(layout: layout, source: source) {
            if try SessionFileAccess.isDirectoryIfPresent(url, relativeTo: layout.sessionURL) != nil { return true }
        }
        return false
    }

    public static func remove(layout: SessionLayout, source: SessionSource) throws {
        for url in urls(layout: layout, source: source) {
            try SessionFileAccess.removeIfPresent(url, relativeTo: layout.sessionURL)
        }
    }
}

/// Storage work a session needs regardless of whether its transcript needs recovery.
public enum SessionStorageMaintenance: String, Sendable, Equatable {
    /// Remove a stale FLAC partial or import timeline.
    case removeTransients
    /// Convert a finalized PCM recording to verified FLAC, or finish removing PCM after the
    /// FLAC state was persisted. Also removes transients.
    case compactRecording

    public static func required(layout: SessionLayout, manifest: SessionManifest) throws -> SessionStorageMaintenance? {
        let storage = try SessionAudioStorageStore(layout: layout).load()
        try storage.validate(for: manifest.source)
        switch storage {
        case .recordingPCM:
            if let metadata = try ProcessingMetadataStore(sessionURL: layout.sessionURL).load(),
               metadata.state == .complete {
                let recovered = try SessionRecovery.recoverJSONL(
                    SessionFileAccess.read(layout.eventsURL, relativeTo: layout.sessionURL)
                )
                if !recovered.droppedIncompleteTail,
                   let state = try ProcessingLogState(lines: recovered.lines, sessionID: manifest.sessionID),
                   metadata.generationID == state.generation.id,
                   state.recognitionCompleted,
                   case .recordedPCM(let checkpoint)? = try layout.audioSource(for: manifest),
                   checkpoint.sampleRate == state.generation.sampleRate {
                    try state.validateRecognitionCompletion(frameCount: checkpoint.committedFrames)
                    return .compactRecording
                }
            }
        case .recordingFLAC:
            if try SessionFileAccess.isDirectoryIfPresent(layout.processingDirectory, relativeTo: layout.sessionURL) != nil {
                return .compactRecording
            }
        case .importedOriginal:
            break
        }
        return try SessionTransientAudio.isPresent(layout: layout, source: manifest.source) ? .removeTransients : nil
    }
}
