import Foundation
import MacAmbientJevCore

/// What the main window says while it has no transcript rows.
struct EmptyTranscriptMessage: Equatable {
    let title: String
    let description: String

    static let queuedText = "処理が進むと、できた行からここに表示します。"

    static let nothingRecorded = EmptyTranscriptMessage(
        title: "文字起こしはまだありません",
        description: "録音を開始するか、音声ファイルを読み込むとここに文字起こしが表示されます。"
    )
    static let savedRecordings = EmptyTranscriptMessage(
        title: "これまでの録音は保存されています",
        description: "「保存済み録音」で録音を選ぶと、文字起こしを読めます。"
    )

    static func recordingContinues(_ description: String) -> EmptyTranscriptMessage {
        EmptyTranscriptMessage(title: "録音は続いています", description: description)
    }

    static func queued(_ description: String) -> EmptyTranscriptMessage {
        EmptyTranscriptMessage(title: "これから文字起こしします", description: description)
    }
}

extension AppState {
    var emptyTranscriptMessage: EmptyTranscriptMessage {
        if let recordingSessionID, isRecordingWithoutLiveText || isRecording {
            return recordingMessage(sessionID: recordingSessionID)
        }
        if let displayedSessionID {
            guard queuedProcessingSessionIDs.contains(displayedSessionID) else { return .nothingRecorded }
            let waitsForModels = processingQueue.modelHeld.contains { $0.sessionID == displayedSessionID }
            return .queued(waitsForModels ? modelPreparation.waitingText : EmptyTranscriptMessage.queuedText)
        }
        return hasSavedRecordings ? .savedRecordings : .nothingRecorded
    }

    private func recordingMessage(sessionID: UUID) -> EmptyTranscriptMessage {
        if case .failed = modelPreparation.phase {
            return .recordingContinues(
                "モデルを準備できなかったため、文字はまだ出ません。設定の「モデルを取得」でやり直すと、録音を止めた後に全文が出ます。"
            )
        }
        if isRecordingWithoutLiveText {
            return .recordingContinues(
                modelPreparation.phase == .ready
                    ? "準備が終わりました。この録音は、止めると全文がここに出ます。次の録音からは、話しながら文字が出ます。"
                    : "初回はモデルの準備が必要なため、録音中は文字が出ません。録音を止めて準備が終わると、全文がここに出ます。"
            )
        }
        if liveTranscription.vadFailureText != nil || liveTranscription.failure(sessionID: sessionID) != nil {
            return .recordingContinues("録音中の文字起こしは止まりました。録音を止めた後に、残りを文字起こしします。")
        }
        switch modelPreparation.phase {
        case .idle, .downloading:
            return .recordingContinues("モデルの準備が終わるまで、文字は出ません。それまでに話した分は、録音を止めた後に出ます。")
        case .loading, .ready, .failed:
            return .recordingContinues("話した内容は、区切りごとにここに出ます。最初の文字が出るまで、30秒以上かかることがあります。")
        }
    }
}
