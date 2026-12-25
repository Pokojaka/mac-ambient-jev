import pathlib
import sys

sources = pathlib.Path(sys.argv[1]) / "app/MacAmbientJev/Sources"
for path, fixed, defective in [
    ("MacAmbientJevPipeline/LiveTranscriptionCoordinator.swift",
     "failureMessage.flatMap {\n                Self.combinedFailureMessage($0, result.systemAudioReleaseFailure)\n            }",
     "Self.combinedFailureMessage(failureMessage, result.systemAudioReleaseFailure)"),
    ("MacAmbientJev/AppState+Processing.swift",
     '"文字起こし処理を一時停止しています"', "UserFacingStatus.processingPausedForHeat.text"),
    ("MacAmbientJev/SavedSessionsView.swift",
     "case .paused: pausedText(session.sessionID)", 'case .paused: "一時停止中（発熱）"'),
]:
    file = sources / path
    text = file.read_text()
    assert text.count(fixed) == 1, path
    file.write_text(text.replace(fixed, defective))
