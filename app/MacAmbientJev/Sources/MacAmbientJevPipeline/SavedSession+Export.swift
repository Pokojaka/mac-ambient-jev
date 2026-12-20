import MacAmbientJevCore

extension SavedSession {
    /// Why the session cannot be exported now, or nil when it can. The Mac app and the Windows engine share this rule.
    public var exportUnavailableReason: String? {
        switch audio {
        case .missing: return "保存済み音声がありません"
        case .unreadable(let reason): return "音声を読めません: \(reason)"
        case .available: break
        }
        switch processingStatus {
        case .corrupted:
            return "文字起こしデータが破損しているため書き出せません"
        case .notProcessed, .running, .paused, .failed:
            return "処理が完了していないため書き出せません"
        case .complete, .classificationPending:
            break
        }
        if !hasTranscriptRows { return SessionExportError.noTranscript.localizedDescription }
        if case .recordedPCM? = audioSource {
            return SessionExportError.recordingNotCompacted.localizedDescription
        }
        return nil
    }
}
