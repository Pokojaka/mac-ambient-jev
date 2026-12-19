import Foundation
import Testing
import MacAmbientJevEngineProtocol
import MacAmbientJevPipeline

@testable import MacAmbientJevEngineHost

@Suite(.timeLimit(.minutes(10))) struct EngineFailuresTests {
    @Test func exportOutOfSpaceBecomesADiskSpaceCommandErrorWithTheOSErrorInDetails() {
        let osError = "セッションファイルへのアクセスに失敗しました (Windows 112): E:\\Exports\\.export-x.partial\\audio.flac"
        let sessionID = UUID()

        let error = EngineFailures.commandError(
            from: SessionExportError.outOfSpace(osError: osError),
            fallback: .exportFailure, stage: .exporting, sessionID: sessionID, recoveryAction: .retry
        )

        #expect(error.code == .diskSpace)
        #expect(error.recoveryAction == .freeDiskSpace)
        #expect(error.stage == .exporting)
        #expect(error.sessionID == EngineFailures.wireID(sessionID))
        #expect(error.message == "書き出し先の空き容量が不足しています。ディスクの空き容量を増やすか、別の書き出し先を選んでください")
        #expect(error.details.map(\.message) == [osError])
    }

    @Test func otherExportErrorsKeepTheFallbackCode() {
        let error = EngineFailures.commandError(
            from: SessionExportError.noTranscript,
            fallback: .exportFailure, stage: .exporting, recoveryAction: .retry
        )

        #expect(error.code == .exportFailure)
        #expect(error.recoveryAction == .retry)
    }
}
