import AppKit
import Foundation
import MacAmbientJevPipeline

/// Work that a quit would interrupt.
enum QuitActivity: Equatable {
    case recording
    case importing
    case processing
    case exporting

    var inProgressText: String {
        switch self {
        case .recording: "録音中です。録音を保存してから終了します。"
        case .importing: "音声ファイルを読み込み中です。読み込みが終わるまで待ってから終了します。"
        case .processing: "文字起こし処理中です。処理を中断し、次回の起動時に再開します。"
        case .exporting: "書き出し中です。書き出しを中断してから終了します。"
        }
    }
}

enum QuitPolicy {
    /// Recording, its start and stop, an import and transcript processing are busy. A pending permission prompt is not.
    static func activities(recordingPhase: RecordingPhase, hasProcessing: Bool) -> [QuitActivity] {
        var activities: [QuitActivity] = []
        switch recordingPhase {
        case .starting, .recording, .stopping: activities.append(.recording)
        case .importing: activities.append(.importing)
        case .idle, .requestingPermission: break
        }
        if hasProcessing { activities.append(.processing) }
        return activities
    }
}

enum QuitStopError: Error, LocalizedError, Equatable {
    case recordingNotSaved(String)
    case recordingDidNotEnd
    case importDidNotEnd

    var errorDescription: String? {
        switch self {
        case .recordingNotSaved(let message): "録音を保存できませんでした: \(message)"
        case .recordingDidNotEnd: "録音を終えられませんでした"
        case .importDidNotEnd: "読み込みを終えられませんでした"
        }
    }
}

@MainActor
protocol QuitFlowEnvironment: AnyObject {
    var quitActivities: [QuitActivity] { get }
    /// Called before the confirmation is shown, so a recording failure that happened earlier is not mistaken for
    /// one that happened after the user chose to quit.
    func beginQuit()
    /// Shows what is in progress; true when the user chose to quit.
    func confirmQuit(_ activities: [QuitActivity]) -> Bool
    /// Stops recording through the Stop path, waits for import, pauses processing for next-launch recovery, and cancels and joins in-flight exports.
    func stopForQuit() async throws
    /// Shows the failure; true when the user chose to quit anyway.
    func confirmQuitAfterFailure(_ message: String) -> Bool
    /// The user cancelled the quit after a failed stop: whatever the stop paused runs again.
    func resumeAfterCancelledQuit() async
}

@MainActor
struct QuitFlow {
    let environment: any QuitFlowEnvironment

    var needsConfirmation: Bool { !environment.quitActivities.isEmpty }

    /// True when the app should terminate.
    func shouldTerminate() async -> Bool {
        let activities = environment.quitActivities
        guard !activities.isEmpty else { return true }
        environment.beginQuit()
        guard environment.confirmQuit(activities) else { return false }
        do {
            try await environment.stopForQuit()
            return true
        } catch {
            if environment.confirmQuitAfterFailure(error.localizedDescription) { return true }
            await environment.resumeAfterCancelledQuit()
            return false
        }
    }
}

@MainActor
final class AppQuitEnvironment: QuitFlowEnvironment {
    private unowned let appState: AppState

    init(appState: AppState) {
        self.appState = appState
    }

    var quitActivities: [QuitActivity] { appState.quitActivities }

    func beginQuit() {
        appState.discardRecordingFailureForQuit()
    }

    func confirmQuit(_ activities: [QuitActivity]) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "処理中ですが終了しますか？"
        alert.informativeText = activities.map(\.inProgressText).joined(separator: "\n")
        Self.addButtons(to: alert)
        return alert.runModal() == .alertFirstButtonReturn
    }

    func stopForQuit() async throws {
        try await appState.stopForQuit()
    }

    func resumeAfterCancelledQuit() async {
        await appState.resumeAfterCancelledQuit()
    }

    func confirmQuitAfterFailure(_ message: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "停止処理に失敗しました"
        alert.informativeText = "\(message)\nこのまま終了しますか？"
        Self.addButtons(to: alert)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func addButtons(to alert: NSAlert) {
        alert.addButton(withTitle: "終了")
        let cancel = alert.addButton(withTitle: "キャンセル")
        cancel.keyEquivalent = "\u{1b}"
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set once by the app before the first window opens.
    static var quitFlow: QuitFlow?
    private var isDecidingQuit = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let flow = Self.quitFlow else {
            preconditionFailure("終了確認が設定される前に終了が要求されました")
        }
        guard !isDecidingQuit else { return .terminateCancel }
        guard flow.needsConfirmation else { return .terminateNow }
        isDecidingQuit = true
        Task { @MainActor in
            let terminate = await flow.shouldTerminate()
            isDecidingQuit = false
            NSApp.reply(toApplicationShouldTerminate: terminate)
        }
        return .terminateLater
    }
}
