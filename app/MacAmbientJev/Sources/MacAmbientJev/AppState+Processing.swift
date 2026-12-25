import AppKit
import AVFoundation
import Combine
import Dispatch
import Foundation
import MacAmbientJevAppleSupport
import MacAmbientJevCore
import MacAmbientJevCapture
import MacAmbientJevPipeline
import MacAmbientJevRuntime
import UniformTypeIdentifiers

extension AppState: SessionProcessingEffects, SessionRecoveryEffects {
    static let maintenanceReprocessMessage = "起動時の保存データの整理中は再処理できません"

    var recoveryStatusSnapshot: SessionRecoveryStatusSnapshot {
        SessionRecoveryStatusSnapshot(
            processing: processingStatusText,
            transcript: transcriptViewModel.statusText
        )
    }

    func recoveryDidChange(_ event: SessionRecoveryEvent) {
        switch event {
        case .maintenanceStarted(let count):
            let text = SessionRecoveryEvent.maintenanceStatusText(count: count)
            processingStatusText = text
            transcriptViewModel.setStatus(text)
        case .maintenanceFinished(let count, let previous):
            let text = SessionRecoveryEvent.maintenanceStatusText(count: count)
            if processingStatusText == text {
                processingStatusText = previous.processing
            }
            if transcriptViewModel.statusText == text {
                transcriptViewModel.setStatus(previous.transcript)
            }
        case .recovering(let count):
            processingStatusText = "未完了の文字起こしを復旧しています（\(count)件）"
        case .reportedFailures(let scanFailures, let maintenanceFailures, let hasRecoveries):
            let failureReport = SessionRecoveryFailureReport(
                scanFailures: scanFailures,
                maintenanceFailures: maintenanceFailures,
                hasRecoveries: hasRecoveries
            )
            if failureReport.marksPartialFailure {
                processingState = .partialFailure(failureReport.message)
            }
            processingStatusText = failureReport.message
        case .failed(let reason):
            processingState = .partialFailure(reason)
            processingStatusText = "未完了セッションを復旧できませんでした: \(reason)"
            transcriptViewModel.setStatus("未完了セッションを復旧できませんでした")
        case .retryEmpty:
            processingStatusText = "再試行が必要な判定はありません"
        case .retryFailed(let reason):
            processingStatusText = "保留中の判定を確認できませんでした: \(reason)"
        }
    }

    func reprocess(sessionID: UUID) async {
        guard !isStoppingForQuit else {
            reportReprocessingError(Self.quitStoppingMessage("再処理を開始"))
            return
        }
        guard !isSessionExporting(sessionID) else {
            reportReprocessingError(SavedSessionOperations.reprocessWhileExportingMessage)
            return
        }
        guard recordingPhase == .idle else {
            reportReprocessingError("録音中または録音・読み込み処理中は再処理できません")
            return
        }
        let queueSnapshot = processingQueue
        guard !queueSnapshot.isMaintainingStorage else {
            reportReprocessingError(Self.maintenanceReprocessMessage)
            return
        }
        if queuedProcessingSessionIDs.contains(sessionID) {
            let message = queueSnapshot.containsProcessing(sessionID)
                ? "このセッションは処理待ち・保留中または実行中のため再処理できません"
                : "このセッションのライブ文字起こし処理中は再処理できません"
            reportReprocessingError(message)
            return
        }
        guard let session = readableSavedSession(sessionID) else {
            reportReprocessingError("保存済みセッションを読み取れないため再処理できません")
            return
        }
        guard session.audioSource != nil else {
            reportReprocessingError("保存済み音声がないため再処理できません")
            return
        }

        selectSavedSession(sessionID: sessionID)
        do {
            try processingCoordinator.enqueueReprocess(sessionID: sessionID)
            forgetSessionExport(sessionID)
            refreshSavedSessions()
        } catch {
            reportReprocessingError(error.localizedDescription)
        }
    }

    private func reportReprocessingError(_ message: String) {
        processingState = .partialFailure(message)
        processingStatusText = message
        transcriptViewModel.setStatus(message)
    }

    func retryDeferredDecisions() async {
        guard !isStoppingForQuit else {
            processingStatusText = Self.quitStoppingMessage("判定の再試行を開始")
            return
        }
        var skippedExportingDecision = false
        await processingCoordinator.retryDeferredDecisions(effects: self, scan: {
            let scan = try SessionRecoveryScanner(sessionsRoot: paths.sessionsRoot).pendingSessions()
            let candidates = scan.candidates.filter { candidate in
                if case .process = candidate.action { return true }
                guard isSessionExporting(candidate.manifest.sessionID) else { return true }
                skippedExportingDecision = true
                return false
            }
            return SessionRecoveryScan(
                candidates: candidates,
                maintenance: scan.maintenance,
                failures: scan.failures
            )
        })
        if skippedExportingDecision {
            processingStatusText = SavedSessionOperations.reprocessWhileExportingMessage
        }
    }

    private func forgetSessionExport(_ sessionID: UUID) {
        savedSessionOperations.forgetExport(sessionID: sessionID)
        exportProbeFailures[sessionID] = nil
    }

    func prepareModels() {
        modelPreparer.ensurePrepared(after: idleReleaseTask)
    }

    /// The Settings button: starts a run, and after a failure it is the only way to start another.
    func retryModelPreparation() {
        guard !isStoppingForQuit else {
            processingStatusText = Self.quitStoppingMessage("モデルの取得を開始")
            return
        }
        modelPreparer.retry(after: idleReleaseTask)
    }

    var modelsReady: Bool { modelPreparer.status.phase == .ready }

    var modelPhase: ModelPreparationStatus.Phase { modelPreparer.status.phase }

    func awaitModelPreparation() async {
        await modelPreparer.runTask?.value
    }

    func modelPreparationDidChange(_ status: ModelPreparationStatus) {
        modelPreparation = status
        switch status.phase {
        case .ready:
            processingCoordinator.resumeModelHeldProcessing()
        case .failed:
            if let held = processingQueue.summaries.first(where: { $0.holdReason == .models }) {
                showWaitingForModels(sessionID: held.sessionID)
            }
        case .downloading, .loading:
            if let held = processingQueue.summaries.first(where: { $0.holdReason == .models }),
               processingStatusText != status.waitingText {
                showWaitingForModels(sessionID: held.sessionID)
            }
        case .idle:
            break
        }
    }

    func showWaitingForModels(sessionID: UUID) {
        let text = modelPreparation.waitingText
        processingState = .backlogged
        processingStatusText = text
        if displayedSessionID == sessionID {
            transcriptViewModel.setStatus(text)
        }
    }

    /// True when nothing uses the models: no recording, live transcription, queued, held, or running processing,
    /// and no model preparation. A download keeps running across recordings and thermal holds.
    var isIdleForRelease: Bool {
        recordingPhase == .idle
            && processingQueue.summaries.isEmpty
            && !processingCoordinator.isDraining
            && processingQueue.currentSessionID == nil
            && processingQueue.claimedSessionIDs.isEmpty
            && liveCoordinator.isASRIdle
            && !modelPreparer.isRunning
    }

    /// Releases ASR sessions once the app is idle. Model loads, live recognition,
    /// and processing wait for a release in progress; the engines load their models again when next used.
    func releaseIdleResourcesIfIdle() {
        guard isIdleForRelease, idleReleaseTask == nil else { return }
        idleReleaseTask = Task { [weak self] in
            guard let self else { return }
            if isIdleForRelease {
                modelPreparer.didUnload()
                await sessionProcessor.releaseIdleResources()
            }
            idleReleaseTask = nil
        }
    }

    func importAudioFile() async {
        guard recordingPhase == .idle else { return }
        guard !isStoppingForQuit else {
            setCaptureStatus(Self.quitStoppingMessage("読み込みを開始"), tone: .error)
            return
        }

        let panel = NSOpenPanel()
        panel.title = "文字起こしする音声ファイルを選択"
        panel.prompt = "読み込む"
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, let sourceURL = panel.url else {
            return
        }
        await importAudio(from: sourceURL)
    }

    func importAudio(from sourceURL: URL) async {
        guard !isStoppingForQuit else {
            setCaptureStatus(Self.quitStoppingMessage("読み込みを開始"), tone: .error)
            return
        }
        recording.beginImport()
        setCaptureStatus(UserFacingStatus.importingAudio.text, tone: .neutral)

        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let importer = RetainedSessionImporter(paths: .trustedApplication(paths), timeZone: .current)
            let retained = try await Task.detached {
                try importer.importRetainedSession(audioURL: sourceURL)
            }.value

            recording.finish()
            showNewSession(retained.sessionID)
            refreshSavedSessions()
            setCaptureStatus(
                "「\(sourceURL.lastPathComponent)」を読み込みました",
                tone: .neutral
            )
            processingCoordinator.enqueue(retained.processing)
        } catch {
            var message = "音声ファイルを読み込めませんでした: \(error.localizedDescription)"
            if let sessionURL = (error as? RetainedImportError)?.createdSession?.sessionURL {
                do {
                    try SessionFileAccess.removeIfPresent(sessionURL, relativeTo: paths.sessionsRoot)
                } catch let cleanupError {
                    message += "（読み込み途中のセッションを削除できませんでした: \(cleanupError.localizedDescription)）"
                }
            }
            recording.finish()
            setCaptureStatus(message, tone: .error)
        }
    }

    func enqueueProcessing(_ request: PendingProcessing) {
        processingCoordinator.enqueue(request)
    }

    func awaitIdleRelease() async {
        await idleReleaseTask?.value
    }

    func liveASRFailure(sessionID: UUID) -> String? {
        liveTranscription.failure(sessionID: sessionID)
    }

    func hasLiveProcessingWorker(sessionID: UUID) -> Bool {
        liveCoordinator.hasWork(sessionID: sessionID)
    }

    func processingStatusHandler(sessionID: UUID) -> NativeSessionProcessor.StatusHandler {
        { [weak self] status in
            let text = status.text
            await MainActor.run {
                guard let self else { return }
                self.processingStatusText = text
                if self.displayedSessionID == sessionID {
                    self.transcriptViewModel.setStatus(text)
                }
            }
        }
    }

    func processingGenerationDidOpen(sessionID: UUID, generationID: UUID) {
        _ = generationID
        processingSessionID = sessionID
    }

    func processingUpdateHandler(sessionID: UUID) -> NativeSessionProcessor.UpdateHandler {
        { [weak self] segments, state in
            await MainActor.run {
                guard let self else { return }
                if state == .complete {
                    self.clearProcessingSession(sessionID)
                }
                guard self.displayedSessionID == sessionID else { return }
                do {
                    try self.transcriptViewModel.update(segments: segments)
                    self.processingState = state
                } catch {
                    let message = "文字起こし表示を更新できませんでした: \(error.localizedDescription)"
                    self.processingState = .partialFailure(message)
                    self.processingStatusText = message
                    self.transcriptViewModel.setStatus(message)
                }
            }
        }
    }

    func processingDidChange(_ event: SessionProcessingEvent) {
        switch event {
        case .backlogged:
            processingState = .backlogged
            processingStatusText = "文字起こし処理が待機中です"
            if displayedSessionIsQueued {
                transcriptViewModel.setStatus("文字起こし処理が待機中です")
            }
        case .held(let item):
            clearProcessingSession(item.sessionID)
            processingState = .backlogged
            let text = if case .inference(let reason) = item.holdReason {
                reason.processingExplanation
            } else {
                "文字起こし処理を一時停止しています"
            }
            processingStatusText = text
            if displayedSessionID == item.sessionID {
                transcriptViewModel.setStatus(text)
            }
        case .heldForModels(let item):
            clearProcessingSession(item.sessionID)
            showWaitingForModels(sessionID: item.sessionID)
        case .began(let item):
            processingState = .running
            if item.kind == .decisionRetry {
                forgetSessionExport(item.sessionID)
            } else {
                processingSessionID = item.sessionID
            }
        case .liveFailed(let failure):
            processingStatusText =
                "ライブ文字起こしは停止しました: \(failure)"
        case .finished(let item, let result):
            if (item.kind == .replacement || item.kind == .decisionRetry),
               result?.disposition != .paused {
                forgetSessionExport(item.sessionID)
            }
            if let result {
                reportFailedProcessing(result)
            }
            clearProcessingSession(item.sessionID)
        case .next:
            processingState = .backlogged
            processingStatusText = "次の文字起こし処理を開始します"
            if displayedSessionIsQueued {
                transcriptViewModel.setStatus("次の文字起こし処理を開始します")
            }
        case .willFinishDrain:
            if processingQueue.summaries.isEmpty,
               recordingPhase == .idle,
               processingState == .running || processingState == .backlogged {
                processingState = .complete
            }
        case .drained:
            releaseIdleResourcesIfIdle()
        }
    }

    private var displayedSessionIsQueued: Bool {
        displayedSessionID.map(processingQueue.sessionIDs.contains) ?? false
    }

    /// A completed run that compaction or cleanup then failed is a failure the user must see.
    private func reportFailedProcessing(_ result: SessionProcessingResult) {
        guard result.disposition == .failed, let message = result.message else { return }
        processingState = .partialFailure(message)
    }
}
