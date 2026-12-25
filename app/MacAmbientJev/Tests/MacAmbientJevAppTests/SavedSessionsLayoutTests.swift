import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MacAmbientJev
import MacAmbientJevCore

@MainActor
@Test("A selected session with a long load error fits the window's minimum height, so the session list keeps its size")
func longUnreadableReasonDoesNotStretchTheSavedSessionsWindow() {
    let sessionURL = URL(fileURLWithPath: "/tmp/sessions/broken")
    let reason = String(repeating: "セッションフォルダのメタデータを読み取れませんでした。", count: 80)
    let sessions = (0..<30).map { index in
        SavedSessionSummary.unreadable(
            sessionURL: index == 0 ? sessionURL : URL(fileURLWithPath: "/tmp/sessions/\(index)"),
            sessionID: nil,
            reason: reason
        )
    }
    let view = SavedSessionsView(
        sessions: sessions,
        selectedSessionURL: sessionURL,
        transcript: LiveTranscriptViewModel(),
        isRecordingOrImporting: false,
        isStoppingForQuit: false,
        isMaintainingStorage: false,
        queuedSessionIDs: [],
        modelHeldSessionIDs: [],
        modelWaitingText: ModelPreparationStatus.waitingForModelsText,
        sessionExports: [:],
        exportProbeFailures: [:],
        hasExportDestination: false,
        onRefresh: {},
        onSelect: { _ in },
        onReprocess: { _ in },
        onExport: { _ in },
        onRevealExport: { _ in },
        onRevealSessionFolder: { _ in }
    )
    let host = NSHostingView(rootView: view)
    host.frame = NSRect(x: 0, y: 0, width: 760, height: 460)
    host.layoutSubtreeIfNeeded()

    #expect(host.fittingSize.height <= 460)
}

@MainActor
@Test("A long transcript scrolls inside the detail instead of stretching the saved sessions window")
func longTranscriptDoesNotStretchTheSavedSessionsWindow() throws {
    let transcript = LiveTranscriptViewModel()
    try transcript.update(segments: (0..<500).map { index in
        try .fixture(
            segmentID: "s\(index)", startMilliseconds: Int64(index) * 1_000, endMilliseconds: Int64(index + 1) * 1_000,
            text: String(repeating: "長い文字起こしの本文です。", count: 10), fillerRanges: [], asrEventSeq: UInt64(index + 1)
        )
    })
    let session = SavedSession(
        sessionID: UUID(), sessionURL: URL(fileURLWithPath: "/tmp/sessions/long"), createdAt: .distantPast,
        source: .recording(.microphone), duration: .seconds(500),
        audio: .available(.importedOriginal(URL(fileURLWithPath: "/tmp/sessions/long/a.wav"), timeline: nil)),
        hasTranscriptRows: true, processingStatus: .complete
    )
    let view = SavedSessionsView(
        sessions: [.readable(session)],
        selectedSessionURL: session.sessionURL,
        transcript: transcript,
        isRecordingOrImporting: false,
        isStoppingForQuit: false,
        isMaintainingStorage: false,
        queuedSessionIDs: [],
        modelHeldSessionIDs: [],
        modelWaitingText: ModelPreparationStatus.waitingForModelsText,
        sessionExports: [:],
        exportProbeFailures: [:],
        hasExportDestination: false,
        onRefresh: {},
        onSelect: { _ in },
        onReprocess: { _ in },
        onExport: { _ in },
        onRevealExport: { _ in },
        onRevealSessionFolder: { _ in }
    )
    let host = NSHostingView(rootView: view)
    host.frame = NSRect(x: 0, y: 0, width: 760, height: 460)
    host.layoutSubtreeIfNeeded()

    #expect(host.fittingSize.height <= 460)
}
