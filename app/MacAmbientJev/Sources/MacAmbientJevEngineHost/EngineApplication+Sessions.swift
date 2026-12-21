import Foundation
import MacAmbientJevCore
import MacAmbientJevEngineProtocol
import MacAmbientJevPipeline

// MARK: Saved sessions

extension EngineApplicationCore {
    /// Formats a session timestamp in Japanese using the caller's time zone.
    ///
    /// Uses Apple's `Date.FormatStyle(date:time:locale:timeZone:)` initializer, available in the installed
    /// Apple Swift 6.4 toolchain. See [Date.FormatStyle](https://developer.apple.com/documentation/foundation/date/formatstyle)
    /// and the [Swift 6.4 release](https://www.swift.org/blog/swift-6.4-released/).
    static func sessionDisplayName(_ date: Date, timeZone: TimeZone) -> String {
        date.formatted(Date.FormatStyle(
            date: .abbreviated,
            time: .shortened,
            locale: Locale(identifier: "ja_JP"),
            timeZone: timeZone
        ))
    }

    /// The catalog, re-read after anything that may have changed it.
    func currentSessions() async throws -> [SavedSessionSummary] {
        while savedSessionsAreStale {
            let version = savedSessionsVersion
            let sessions = try await sessionCatalogLookup(paths.sessionsRoot)
            guard savedSessionsVersion == version else { continue }
            savedSessionOperations.replaceSessions(sessions)
            savedSessionsAreStale = false
        }
        return savedSessionOperations.sessions
    }

    func readableSession(_ sessionID: UUID) async throws -> SavedSession {
        _ = try await currentSessions()
        guard let session = savedSessionOperations.readableSession(sessionID) else {
            throw EngineFailures.commandError(
                .sessionNotFound, "保存済み録音が見つからないか、読み取れません", stage: .recovery,
                sessionID: sessionID, recoveryAction: .inspectSession
            )
        }
        return session
    }

    private func status(of session: SavedSession) -> EngineSessionStatus {
        let id = session.sessionID
        if recording.sessionID == id, recording.phase != .idle { return .recording }
        if processingQueue.currentSessionID == id { return .processing }
        if processingQueue.sessionIDs.contains(id) { return .queued }
        switch session.processingStatus {
        case .complete, .classificationPending: return .complete
        case .running: return .processing
        case .notProcessed: return .queued
        case .paused, .failed, .corrupted: return .failed
        }
    }
}

// MARK: EngineSessionHandling

extension EngineApplicationCore: EngineSessionHandling {
    func sessionSummary(_ summary: SavedSessionSummary) throws -> EngineSessionSummary {
        switch summary {
        case let .unreadable(sessionURL, sessionID, reason):
            let disabledReason = "保存済み録音が見つからないか、読み取れません"
            return try EngineSessionSummary(
                folderID: sessionURL.lastPathComponent,
                sessionID: sessionID.map(EngineFailures.wireID),
                status: .unreadable,
                error: EngineFailures.failure(
                    code: .filesystem,
                    message: reason,
                    stage: .recovery,
                    sessionID: sessionID,
                    severity: .error,
                    recoveryAction: .inspectSession,
                    details: [EngineFailures.detail(
                        domain: "catalog", code: "unreadable", message: reason, path: sessionURL.path
                    )]
                ),
                displayName: "日時を読み取れません",
                statusText: "読み込みエラー: \(reason)",
                folderPath: sessionURL.path,
                exportPath: nil,
                exportWarning: nil,
                reprocessDisabledReason: disabledReason,
                retryDecisionsDisabledReason: disabledReason,
                exportDisabledReason: disabledReason,
                metadata: .unreadable(reason: reason)
            )

        case let .readable(session):
            let audio: EngineSessionAudio
            let audioDisabledReason: String?
            switch session.audio {
            case .available:
                audio = .available
                audioDisabledReason = nil
            case .missing:
                audio = .missing
                audioDisabledReason = "保存済み音声がありません"
            case .unreadable(let reason):
                audio = .unreadable(reason: reason)
                audioDisabledReason = "音声を読めません: \(reason)"
            }

            let source: EngineSessionSource
            switch session.source {
            case .recording(.microphone):
                source = .microphone
            case .recording(.systemAudio):
                source = .systemAudio
            case .imported(let originalFilename):
                source = .imported(originalFilename: originalFilename)
            }

            let statusText: String
            if let audioDisabledReason {
                statusText = audioDisabledReason
            } else {
                statusText = switch session.processingStatus {
                case .notProcessed: "未処理"
                case .running: "処理中"
                case .paused: "処理は中断されました。次回の起動時に再開できます"
                case .complete: session.hasTranscriptRows ? "文字起こしあり" : "処理完了"
                case .classificationPending: "文字起こしあり・判定を再試行"
                case .failed(let reason): "再処理が必要: \(reason ?? "処理に失敗しました")"
                case .corrupted: "文字起こしデータが破損しています（音声から再処理できます）"
                }
            }

            let sessionID = session.sessionID
            let busySession = isSessionBusy(sessionID)
            let sessionExporting = isSessionExporting(sessionID)
            let reprocessDisabledReason: String?
            if let error = processingAdmissionError(stage: .processing) {
                reprocessDisabledReason = error.message
            } else if recording.phase == .importing {
                reprocessDisabledReason = "音声ファイルを読み込んでいるため処理を開始できません"
            } else if recording.phase != .idle {
                reprocessDisabledReason = "録音または取り込みを実行中です"
            } else if settings == nil {
                reprocessDisabledReason = "設定を保存してから処理を開始してください"
            } else if inference == nil {
                reprocessDisabledReason = "モデルを構成できません"
            } else if processingQueue.containsProcessing(sessionID) || recording.sessionID == sessionID {
                reprocessDisabledReason = "このセッションは処理待ちまたは処理中です"
            } else if liveCoordinator.hasWork(sessionID: sessionID) {
                reprocessDisabledReason = "このセッションのライブ文字起こし処理中です"
            } else if sessionExporting {
                reprocessDisabledReason = SavedSessionOperations.reprocessWhileExportingMessage
            } else if let audioDisabledReason {
                reprocessDisabledReason = audioDisabledReason
            } else if modelPreparationFailure != nil {
                reprocessDisabledReason = Self.failedPreparationGuide
            } else {
                reprocessDisabledReason = nil
            }
            let retryDecisionsDisabledReason = reprocessDisabledReason
                ?? (settings?.decisionsEnabled != true ? "判定が無効のため再試行できません"
                    : !session.hasTranscriptRows ? "文字起こしがないため判定を再試行できません"
                    : session.processingStatus != .classificationPending ? "保留中の判定がありません" : nil)

            let exportState: SessionExportState? = busySession ? nil
                : sessionExporting ? .exporting
                : savedSessionOperations.exportState(sessionID: sessionID)
            var exportPath: String?
            var exportWarning: String?
            var exportProbeFailure: String?
            if case .exported(let result)? = exportState {
                exportPath = result.folder.path
                exportWarning = result.warning?.localizedDescription
            } else if exportState == nil, !busySession, !sessionExporting,
                      let destinationPath = settings?.exportDestinationPath,
                      session.exportUnavailableReason == nil {
                do {
                    let destination = try ExportDestinationPath.resolve(destinationPath).url
                    let folder = destination.appending(
                        path: session.sessionURL.lastPathComponent, directoryHint: .isDirectory
                    )
                    if try SessionFileAccess.isDirectoryIfPresent(folder, relativeTo: destination) == true,
                       SessionExportLayout.existingExport(folder: folder, session: session) == .current {
                        savedSessionOperations.recordExistingExport(
                            .exported(SessionExportResult(folder: folder, warning: nil)), sessionID: sessionID
                        )
                        exportPath = folder.path
                    }
                } catch {
                    exportProbeFailure = "書き出し先を確認できません: \(error.localizedDescription)"
                }
            }
            let exportError: EngineFailure?
            let exportFailureMessage: String?
            if case let .failed(message)? = exportState {
                exportFailureMessage = message
            } else {
                exportFailureMessage = exportProbeFailure
            }
            if let message = exportFailureMessage {
                exportError = EngineFailures.failure(
                    code: .exportFailure,
                    message: message,
                    stage: .exporting,
                    sessionID: sessionID,
                    severity: .error,
                    recoveryAction: .retry
                )
            } else {
                exportError = nil
            }

            let needsFLAC: Bool
            if case .recordedPCM? = session.audioSource {
                needsFLAC = true
            } else {
                needsFLAC = false
            }
            let exportDisabledReason: String?
            if isShuttingDown {
                exportDisabledReason = "終了処理中のため書き出しを開始できません"
            } else if busySession {
                exportDisabledReason = "このセッションは処理中のため書き出せません"
            } else if sessionExporting {
                exportDisabledReason = SavedSessionOperations.exportBusyMessage
            } else {
                exportDisabledReason = session.exportUnavailableReason
            }

            let status = status(of: session)
            return try EngineSessionSummary(
                folderID: session.sessionURL.lastPathComponent,
                sessionID: EngineFailures.wireID(sessionID),
                status: status,
                error: exportError,
                displayName: Self.sessionDisplayName(session.createdAt, timeZone: timeZone),
                statusText: needsFLAC && session.hasTranscriptRows && status == .complete
                    ? "\(statusText)。\(SessionExportError.recordingNotCompacted.localizedDescription)"
                    : statusText,
                folderPath: session.sessionURL.path,
                exportPath: exportPath,
                exportWarning: exportWarning,
                reprocessDisabledReason: reprocessDisabledReason,
                retryDecisionsDisabledReason: retryDecisionsDisabledReason,
                exportDisabledReason: exportDisabledReason,
                metadata: .readable(
                    createdAt: session.createdAt.timeIntervalSince1970,
                    source: source,
                    audio: audio,
                    hasTranscript: session.hasTranscriptRows
                )
            )
        }
    }

    func list(_ payload: EngineSessionListPayload, context: EngineRequestContext) async throws -> EngineSessionListResult {
        let snapshot: EngineSessionListSnapshot
        let isFirstPage = payload.cursor == nil
        if isFirstPage {
            savedSessionsAreStale = true
            savedSessionsVersion += 1
            let sessions = try await currentSessions().map { try sessionSummary($0) }
            snapshot = try EngineSessionListSnapshot(
                sessions: sessions,
                navigation: EnginePageNavigation(limit: payload.limit)
            )
        } else {
            guard let retained = sessionListSnapshot else {
                throw EngineFailures.commandError(
                    .invalidCursor, "cursor に対応する保存済み録音一覧がありません", stage: .protocolValidation
                )
            }
            snapshot = retained
        }

        let location = try snapshot.navigation.location(cursor: payload.cursor, limit: payload.limit)
        let sessions = snapshot.sessions
        let end = try snapshot.pageSizer.end(from: location.start, limit: payload.limit)

        let cursors = snapshot.navigation.cursors(for: location, end: end, total: sessions.count)
        let result = try EngineSessionListResult(
            sessions: Array(sessions[location.start..<end]),
            nextCursor: cursors.next,
            previousCursor: cursors.previous
        )
        if isFirstPage {
            sessionListSnapshot = snapshot
        }
        return result
    }

    func inspect(
        _ payload: EngineSessionInspectPayload,
        context: EngineRequestContext
    ) async throws -> EngineSessionSummary {
        savedSessionsAreStale = true
        savedSessionsVersion += 1
        guard let catalogSummary = try await currentSessions().first(where: {
            $0.sessionURL.lastPathComponent == payload.folderID
        }) else {
            throw EngineFailures.commandError(
                .sessionNotFound,
                "保存済み録音のフォルダが見つかりません: \(payload.folderID)",
                stage: .recovery,
                recoveryAction: .inspectSession
            )
        }
        let summary = try sessionSummary(catalogSummary)
        let maxID = try EngineID(UInt64.max)
        let output = try EngineOutput(
            version: 1,
            sequence: maxID,
            requestID: maxID,
            event: .completed(.sessionInspect(summary))
        )
        do {
            _ = try EngineCodec.encodeOutput(output)
        } catch EngineProtocolError.lineTooLong {
            throw EngineFailures.commandError(
                .filesystem,
                "保存済み録音の情報が大きすぎて詳細を返せません",
                stage: .recovery,
                recoveryAction: .inspectSession
            )
        }
        return summary
    }

    private func isSessionBusy(_ sessionID: UUID) -> Bool {
        processingQueue.containsProcessing(sessionID)
            || recording.sessionID == sessionID
            || liveCoordinator.hasWork(sessionID: sessionID)
    }

    private func isSessionExporting(_ sessionID: UUID) -> Bool {
        savedSessionOperations.isExporting(sessionID: sessionID, processingCoordinator: processingCoordinator)
    }

    func importSession(_ payload: EngineImportPayload, context: EngineRequestContext) async throws -> EngineSessionPayload {
        try await performMutation { [self] in
            try await importRetained(payload, context: context)
        }
    }

    private func importRetained(_ payload: EngineImportPayload, context: EngineRequestContext) async throws -> EngineSessionPayload {
        try requireAcceptingProcessing(stage: .importing)
        guard recording.phase == .idle else {
            throw EngineFailures.commandError(
                .busy, "録音中は取り込めません", stage: .importing, recoveryAction: .retry
            )
        }
        guard (payload.inputPath as NSString).isAbsolutePath else {
            throw EngineFailures.commandError(
                .filesystem, "input_path は絶対パスで指定してください: \(payload.inputPath)", stage: .importing
            )
        }
        recording.beginImport()
        setRecordingStatus(UserFacingStatus.importingAudio.text, tone: .neutral)
        stateDidChange()
        defer {
            recording.finish()
            stateDidChange()
            processingCoordinator.resumeModelHeldProcessing()
        }
        let audioURL = URL(fileURLWithPath: payload.inputPath)
        let importer = RetainedSessionImporter(paths: .trustedApplication(paths), timeZone: timeZone)
        let importRetainedSession = self.importRetainedSession
        let retained: RetainedSession
        do {
            retained = try await Task.detached(executorPreference: BlockingIOExecutor.shared) {
                try await importRetainedSession(audioURL, importer)
            }.value
            setRecordingStatus("「\(audioURL.lastPathComponent)」を読み込みました", tone: .neutral)
        } catch {
            var statusText = "音声ファイルを読み込めませんでした: \(error.localizedDescription)"
            var cleanupErrors: [EngineErrorDetail] = []
            var sessionID: UUID?
            if let retainedError = error as? RetainedImportError, let created = retainedError.createdSession {
                sessionID = created.sessionID
                do {
                    try SessionFileAccess.removeIfPresent(created.sessionURL, relativeTo: paths.sessionsRoot)
                } catch {
                    statusText += "（読み込み途中のセッションを削除できませんでした: \(error.localizedDescription)）"
                    cleanupErrors.append(EngineFailures.detail(
                        domain: "import", code: "cleanup", message: error.localizedDescription, path: created.sessionURL.path
                    ))
                }
            }
            setRecordingStatus(statusText, tone: .error)
            let underlying = (error as? RetainedImportError)?.underlying ?? error
            throw EngineFailures.commandError(
                .filesystem, "音声ファイルを読み込めませんでした: \(underlying.localizedDescription)", stage: .importing,
                sessionID: sessionID, details: [EngineFailures.detail(for: underlying)], cleanupErrors: cleanupErrors
            )
        }
        savedSessionsAreStale = true
        savedSessionsVersion += 1
        processingCoordinator.enqueue(retained.processing)
        return try EngineSessionPayload(sessionID: EngineFailures.wireID(retained.sessionID))
    }

    private func requireReprocessAdmissible(sessionID: UUID) throws {
        try Task.checkCancellation()
        if recording.sessionID == sessionID {
            throw EngineFailures.commandError(
                .busy, "このセッションは録音中のため再処理できません",
                stage: .processing, sessionID: sessionID, recoveryAction: .retry
            )
        }
        try requireAcceptingProcessing(stage: .processing)
        guard recording.phase == .idle else {
            throw EngineFailures.commandError(
                .busy, "録音中または録音・読み込み処理中は再処理できません",
                stage: .processing, sessionID: sessionID, recoveryAction: .retry
            )
        }
        if processingQueue.containsProcessing(sessionID) {
            throw EngineFailures.commandError(
                .busy, "このセッションは処理待ち・保留中または実行中のため再処理できません",
                stage: .processing, sessionID: sessionID, recoveryAction: .retry
            )
        }
        if liveCoordinator.hasWork(sessionID: sessionID) {
            throw EngineFailures.commandError(
                .busy, "このセッションのライブ文字起こし処理中は再処理できません",
                stage: .processing, sessionID: sessionID, recoveryAction: .retry
            )
        }
        if isSessionExporting(sessionID) {
            throw EngineFailures.commandError(
                .busy, SavedSessionOperations.reprocessWhileExportingMessage,
                stage: .processing, sessionID: sessionID, recoveryAction: .retry
            )
        }
    }

    private func requireDecisionRetryAdmissible(sessionID: UUID) throws {
        try Task.checkCancellation()
        try requireAcceptingProcessing(stage: .decisions)
        let settings = try requireSettings(stage: .decisions)
        _ = try requireConfiguredInference(stage: .decisions)
        guard recording.phase == .idle else {
            throw EngineFailures.commandError(
                .busy, "録音中は判定を再試行できません", stage: .decisions, sessionID: sessionID, recoveryAction: .retry
            )
        }
        guard !processingQueue.containsProcessing(sessionID),
              recording.sessionID != sessionID,
              !liveCoordinator.hasWork(sessionID: sessionID) else {
            throw EngineFailures.commandError(
                .busy, "このセッションは処理待ちまたは処理中です", stage: .decisions,
                sessionID: sessionID, recoveryAction: .retry
            )
        }
        if isSessionExporting(sessionID) {
            throw EngineFailures.commandError(
                .busy, SavedSessionOperations.reprocessWhileExportingMessage,
                stage: .decisions, sessionID: sessionID, recoveryAction: .retry
            )
        }
        guard settings.decisionsEnabled else {
            throw EngineFailures.commandError(
                .invalidSettings, "判定が無効のため再試行できません", stage: .decisions, sessionID: sessionID,
                recoveryAction: .replaceSettings
            )
        }
    }

    func reprocess(_ payload: EngineSessionPayload, context: EngineRequestContext) async throws -> EngineSessionPayload {
        let sessionID = try EngineFailures.sessionID(payload.sessionID, stage: .processing)
        try requireReprocessAdmissible(sessionID: sessionID)
        _ = try requireSettings(stage: .processing)
        let session = try await readableSession(sessionID)
        try requireReprocessAdmissible(sessionID: sessionID)
        _ = try requireSettings(stage: .processing)
        guard session.audioSource != nil else {
            throw EngineFailures.commandError(
                .filesystem, "保存済み音声がないため再処理できません", stage: .processing, sessionID: sessionID,
                recoveryAction: .inspectSession
            )
        }
        if let error = modelPreparationError(sessionID: sessionID) { throw error }
        _ = try requireConfiguredInference(stage: .processing)

        let requestID: UUID
        do {
            requestID = try processingCoordinator.enqueueReprocess(sessionID: sessionID)
            savedSessionOperations.forgetExport(sessionID: sessionID)
        } catch let error as SessionProcessingAdmissionError {
            guard case .busy(let message) = error else { throw error }
            throw EngineFailures.commandError(
                .busy, message, stage: .processing, sessionID: sessionID, recoveryAction: .retry
            )
        }
        completions.register(requestID: requestID)
        stateDidChange()
        return try await awaitCompletion(
            requestID: requestID, sessionID: sessionID, kind: .processing,
            payload: payload, stage: .processing
        )
    }

    func retryDecisions(_ payload: EngineSessionPayload, context: EngineRequestContext) async throws -> EngineSessionPayload {
        let sessionID = try EngineFailures.sessionID(payload.sessionID, stage: .decisions)
        try requireDecisionRetryAdmissible(sessionID: sessionID)
        _ = try await readableSession(sessionID)
        let sessionsRoot = paths.sessionsRoot
        let inspection: SessionInspection
        do {
            inspection = try await Task.detached(executorPreference: BlockingIOExecutor.shared) {
                try SessionRecoveryScanner(sessionsRoot: sessionsRoot)
                    .inspect(sessionID: sessionID, includeFailed: false)
            }.value
        } catch {
            throw EngineFailures.commandError(
                from: error, fallback: .filesystem, stage: .decisions, sessionID: sessionID,
                recoveryAction: .retry
            )
        }

        let requests = inspection.recovery
            .flatMap { SessionRecoveryPlan($0.action).decisionRetryRequest(sessionID: sessionID) }
            .map { [$0] } ?? []
        try requireDecisionRetryAdmissible(sessionID: sessionID)
        if let error = modelPreparationError(sessionID: sessionID) { throw error }
        guard !requests.isEmpty else { return payload }
        savedSessionOperations.forgetExport(sessionID: sessionID)
        for request in requests {
            completions.register(requestID: request.requestID)
        }
        for request in requests { processingCoordinator.enqueue(request) }
        stateDidChange()
        for request in requests {
            _ = try await awaitCompletion(
                requestID: request.requestID, sessionID: sessionID, kind: .decisionRetry,
                payload: payload, stage: .decisions
            )
        }
        return payload
    }

    private func processingAdmissionError(stage: EngineStage) -> EngineCommandError? {
        guard !isShuttingDown else {
            return EngineFailures.commandError(.cancelled, "終了処理中のため処理を開始できません", stage: stage)
        }
        guard !processingQueue.isMaintainingStorage else {
            return EngineFailures.commandError(
                .busy, "起動時の保存データの整理が終わるまで処理を開始できません", stage: stage, recoveryAction: .retry
            )
        }
        let processingCount = processingQueue.summaries.count
        guard processingCount < EngineApplicationCore.queueLimit else {
            return EngineFailures.commandError(
                .busy, "処理待ちが上限に達しているため処理を開始できません", stage: stage, recoveryAction: .retry
            )
        }
        return nil
    }

    private func requireAcceptingProcessing(stage: EngineStage) throws {
        if let error = processingAdmissionError(stage: stage) { throw error }
    }

    private func awaitCompletion(
        requestID: UUID, sessionID: UUID, kind: EngineCompletionRegistry.Kind,
        payload: EngineSessionPayload, stage: EngineStage
    ) async throws -> EngineSessionPayload {
        switch try await completions.wait(requestID: requestID) {
        case .completed:
            return payload
        case let .failed(message):
            throw EngineFailures.commandError(
                .processingFailure, message, stage: stage, sessionID: sessionID,
                recoveryAction: kind == .processing ? .reprocess : .retryDecisions
            )
        case .commandFailure(let error):
            throw error
        case .paused:
            throw EngineFailures.commandError(
                .cancelled, "処理は中断されました。次回の起動時に再開できます", stage: stage, sessionID: sessionID,
                severity: .warning, recoveryAction: .reprocess
            )
        }
    }

    func export(_ payload: EngineExportPayload, context: EngineRequestContext) async throws -> EngineExportResult {
        guard !isShuttingDown else {
            throw EngineFailures.commandError(.cancelled, "終了処理中のため書き出しを開始できません", stage: .shutdown)
        }
        let sessionID = try EngineFailures.sessionID(payload.sessionID, stage: .exporting)
        guard (payload.destinationPath as NSString).isAbsolutePath else {
            throw EngineFailures.commandError(
                .exportFailure, "destination_path は絶対パスで指定してください: \(payload.destinationPath)",
                stage: .exporting, sessionID: sessionID
            )
        }
        let result = try await performMutation { [self] in
            // The session is read here, after the last await, so the checks and `beginExport` see one state.
            let session = try await readableSession(sessionID)
            try requireMutationAdmission()
            guard !isSessionBusy(session.sessionID) else {
                throw EngineFailures.commandError(
                    .busy, "このセッションは処理中のため書き出せません", stage: .exporting,
                    sessionID: session.sessionID, recoveryAction: .retry
                )
            }
            guard !isSessionExporting(session.sessionID) else {
                throw EngineFailures.commandError(
                    .busy, SavedSessionOperations.exportBusyMessage, stage: .exporting,
                    sessionID: session.sessionID, recoveryAction: .retry
                )
            }
            // A PCM recording that only waits for storage maintenance is refused by `beginExport` as busy;
            // any other reason keeps the session unexportable after maintenance too.
            var exportBlock = session.exportUnavailableReasonBesidesCompaction
            if exportBlock == nil, !processingQueue.isMaintainingStorage { exportBlock = session.exportUnavailableReason }
            if let reason = exportBlock {
                throw EngineFailures.commandError(
                    .exportFailure, reason, stage: .exporting, sessionID: session.sessionID, recoveryAction: .inspectSession
                )
            }
            return try await exportTrackedBundle(session, to: payload.destinationPath)
        }
        return try EngineExportResult(sessionID: payload.sessionID, destinationPath: result.folder.path)
    }

    /// Exports to the destination that is configured when the write begins. The settings are read in the
    /// same synchronous step as `beginExport`, so no await can separate the destination from the write.
    func autoExportBundle(_ session: SavedSession) async throws {
        try await performMutation { [self] in
            guard let settings, settings.automaticExport else { return }
            guard let destination = settings.exportDestinationPath else {
                report(EngineFailures.failure(
                    code: .exportFailure, message: "自動書き出しは有効ですが、書き出し先が設定されていません", stage: .exporting,
                    sessionID: session.sessionID, severity: .error, recoveryAction: .replaceSettings
                ))
                return
            }
            _ = try await exportTrackedBundle(session, to: destination)
        }
    }

    /// A write's outcome is cached only when it targets the configured destination as of `beginExport`, decided
    /// in the same synchronous step; a later destination change discards the attempt through
    /// `SavedSessionOperations.resetExportDestination()`, so the end of the write compares nothing.
    private func exportTrackedBundle(_ session: SavedSession, to destination: String) async throws -> SessionExportResult {
        let explicit: ResolvedExportDestination
        do {
            explicit = try ExportDestinationPath.resolve(destination)
        } catch {
            throw EngineFailures.commandError(
                from: error, fallback: .exportFailure, stage: .exporting, sessionID: session.sessionID, recoveryAction: .retry
            )
        }
        let cacheable = settings?.exportDestinationPath.map { configured in
            configured == destination || ((try? ExportDestinationPath.resolve(configured))
                .map { ExportDestinationIdentity.isSame(explicit, $0) } ?? false)
        } ?? false
        let attempt: SessionExportAttempt
        switch savedSessionOperations.beginExport(
            session, isMaintainingStorage: processingQueue.isMaintainingStorage, cacheable: cacheable
        ) {
        case .alreadyExporting:
            throw EngineFailures.commandError(
                .busy, SavedSessionOperations.exportBusyMessage, stage: .exporting,
                sessionID: session.sessionID, recoveryAction: .retry
            )
        case let .blocked(message):
            throw EngineFailures.commandError(
                .busy, message, stage: .exporting, sessionID: session.sessionID, recoveryAction: .retry
            )
        case .ready(let started):
            attempt = started
        }
        do {
            let result = try await exportSessionBundle(session, explicit)
            savedSessionOperations.completeExport(attempt, result: result)
            return result
        } catch {
            savedSessionOperations.failExport(attempt, message: error.localizedDescription)
            throw EngineFailures.commandError(
                from: error, fallback: .exportFailure, stage: .exporting, sessionID: session.sessionID, recoveryAction: .retry
            )
        }
    }
}

/// The one rule for whether two export destination paths name the same directory, shared by `settings.replace`
/// (does the cache survive) and `exportTrackedBundle` (may the outcome be cached). Raw paths resolve with
/// `ExportDestinationPath.resolve`; `exportTrackedBundle` writes using that same resolved value. Windows ignores
/// case, while Darwin also matches existing filesystem identities.
enum ExportDestinationIdentity {
    static func isSame(_ lhs: String?, _ rhs: String?) throws -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return isSame(try ExportDestinationPath.resolve(lhs), try ExportDestinationPath.resolve(rhs))
    }

    static func isSame(_ lhs: ResolvedExportDestination, _ rhs: ResolvedExportDestination) -> Bool {
        let left = lhs.url.path
        let right = rhs.url.path
        if left == right { return true }
        #if os(Windows)
        return withoutExtendedPrefix(left) == withoutExtendedPrefix(right)
        #elseif canImport(Darwin)
        return isSameFilesystemObject(left, right)
        #else
        return false
        #endif
    }

    #if os(Windows)
    /// `\\?\C:\x` and `C:\x`, `\\?\UNC\server\share` and `\\server\share` name the same directory; the DOS device
    /// namespace (`\\.\`) is kept apart.
    private static func withoutExtendedPrefix(_ path: String) -> String {
        let normalized = path.replacingOccurrences(of: "\\", with: "/").lowercased()
        if normalized.hasPrefix("//?/unc/") { return "//" + normalized.dropFirst(8) }
        let chars = Array(normalized)
        if normalized.hasPrefix("//?/"), chars.count >= 6, chars[5] == ":" { return String(normalized.dropFirst(4)) }
        return normalized
    }
    #endif

    #if !os(Windows) && canImport(Darwin)
    private static func isSameFilesystemObject(_ left: String, _ right: String) -> Bool {
        func identifier(_ path: String) -> NSObject? {
            let values = try? URL(fileURLWithPath: path, isDirectory: true).resourceValues(forKeys: [.fileResourceIdentifierKey])
            return values?.fileResourceIdentifier as? NSObject
        }
        guard let leftID = identifier(left), let rightID = identifier(right) else { return false }
        return leftID.isEqual(rightID)
    }
    #endif
}
