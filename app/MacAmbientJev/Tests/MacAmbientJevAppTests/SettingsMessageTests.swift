import Foundation
import Testing
@testable import MacAmbientJev
import MacAmbientJevCore
import MacAmbientJevRuntime

@MainActor
private func makeState(root: URL, defaults: UserDefaults, sessionsRoot: URL) -> AppState {
    let paths = AppPaths(applicationSupportURL: root, cacheURL: root, sessionsRootOverride: sessionsRoot)
    return AppState(
        paths: paths, captureEngine: FakeAppCaptureEngine(), microphoneAccess: { false },
        pausesProcessing: true, userDefaults: defaults, engines: productionEngines(paths: paths),
        modelProvisioning: ReadyModelProvisioning(),
        makeLiveVADSession: idleLiveVADFactory(),
        thermalMonitor: TestThermalMonitor(.nominal),
        liveTranscriptionSleep: { try await Task.sleep(for: $0) }
    )
}

@MainActor
@Test("Fixing the auto-export setting clears only the unreadable-setting message")
func autoExportSettingChangeClearsOnlyItsOwnMessage() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, _) = try temporaryDefaults()
    let state = makeState(root: root, defaults: defaults, sessionsRoot: root)
    state.exportDirectoryPath = "/tmp/export"

    defaults.set("yes", forKey: ExportDestinationStore.autoExportKey)
    await state.autoExportIfEnabled(sessionID: UUID())
    let unreadable = try #require(state.exportDestinationMessage)
    #expect(state.processingStatusText == unreadable)

    defaults.set(true, forKey: ExportDestinationStore.autoExportKey)
    state.autoExportSettingDidChange()
    #expect(state.exportDestinationMessage == nil)
    #expect(state.processingStatusText == nil)

    state.exportDestinationMessage = "書き出し先フォルダが見つかりません"
    state.processingStatusText = "別の状態"
    state.autoExportSettingDidChange()
    #expect(state.exportDestinationMessage == "書き出し先フォルダが見つかりません")
    #expect(state.processingStatusText == "別の状態")
}

@MainActor
@Test("Revealing a missing sessions folder reports on its own message and leaves the export-destination error alone")
func sessionsRootRevealFailureIsSeparateFromExportDestinationMessage() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let (defaults, _) = try temporaryDefaults()
    let state = makeState(
        root: root, defaults: defaults, sessionsRoot: root.appending(path: "absent", directoryHint: .isDirectory)
    )
    state.exportDestinationMessage = "書き出し先フォルダが見つかりません"

    state.revealSessionsRoot()

    #expect(state.exportDestinationMessage == "書き出し先フォルダが見つかりません")
    #expect(state.sessionsRootMessage == SessionFolderRevealError.sessionsRootMissing.localizedDescription)
}
