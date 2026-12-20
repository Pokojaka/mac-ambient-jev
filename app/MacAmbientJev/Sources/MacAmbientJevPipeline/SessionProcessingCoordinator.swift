import Foundation
import MacAmbientJevCore

public protocol SessionProcessingExecuting: Sendable {
    func processSession(
        sessionID: UUID,
        pacingMode: ASRPacingMode,
        shouldPause: @escaping NativeSessionProcessor.PauseCheck,
        onPhase: @escaping NativeSessionProcessor.PhaseHandler,
        metadataPolicy: SessionProcessingPolicy,
        onStatus: @escaping NativeSessionProcessor.StatusHandler,
        onUpdate: @escaping NativeSessionProcessor.UpdateHandler,
        onGenerationOpened: @escaping NativeSessionProcessor.GenerationOpenedHandler
    ) async -> SessionProcessingResult

    func retryContentPrioritySession(
        sessionID: UUID,
        boundarySegments: [SegmentTextReference],
        clauses: [ClauseReference],
        onStatus: @escaping NativeSessionProcessor.StatusHandler,
        onUpdate: @escaping NativeSessionProcessor.UpdateHandler
    ) async -> SessionProcessingResult

    func cancelLiveTranscription(sessionID: UUID) async

    /// True when the session's generation holds a durable ASR failure that processing reports as failed.
    func hasUnresolvedASRFailure(sessionID: UUID) async throws -> Bool
}

extension NativeSessionProcessor: SessionProcessingExecuting {}

public enum SessionProcessingEvent {
    case backlogged
    case held(ProcessingQueueItemSummary)
    case heldForModels(ProcessingQueueItemSummary)
    case began(ProcessingQueueItemSummary)
    case liveFailed(String)
    case finished(ProcessingQueueItemSummary, SessionProcessingResult?)
    case next
    case willFinishDrain
    case drained
}

@MainActor
public protocol SessionProcessingEffects: AnyObject {
    var pausesProcessing: Bool { get }

    /// True once the models are fetched, verified and loaded.
    var modelsReady: Bool { get }
    /// Starts fetching, verifying and loading the models unless that is running or has failed.
    func prepareModels()
    func awaitIdleRelease() async
    func processingStatusHandler(sessionID: UUID) -> NativeSessionProcessor.StatusHandler
    func processingUpdateHandler(sessionID: UUID) -> NativeSessionProcessor.UpdateHandler
    func processingGenerationDidOpen(sessionID: UUID, generationID: UUID)
    func waitForLiveASRDrain(sessionID: UUID) async -> LiveASRDrainOutcome
    func liveASRFailure(sessionID: UUID) -> String?
    func cleanupLiveASRState(sessionID: UUID)
    var recordingSessionID: UUID? { get }
    func hasLiveProcessingWorker(sessionID: UUID) -> Bool
    func refreshSavedSessions()
    func autoExportIfEnabled(sessionID: UUID) async
    func processingQueueDidChange(_ snapshot: ProcessingQueueSnapshot)
    func processingDidChange(_ event: SessionProcessingEvent)
}

public enum SessionProcessingAdmissionError: Error, LocalizedError, Equatable {
    case busy(String)

    public var errorDescription: String? {
        switch self {
        case .busy(let message): message
        }
    }
}

@MainActor
public final class SessionProcessingCoordinator {
    private weak var effects: (any SessionProcessingEffects)?
    private let processor: any SessionProcessingExecuting
    private var queue = SessionProcessingQueue() {
        didSet { effects?.processingQueueDidChange(queue.snapshot) }
    }
    private let thermalMonitor: any ThermalMonitoring
    private var thermalObservation: (any ThermalStateObservation)?
    private var thermalRecoveryEnabled = true
    /// The current request's live worker reported a durable failure while the request was being decided.
    private var liveFailureDuringAttempt: UUID?
    private var task: Task<Void, Never>?
    /// Sessions whose auto-export waits or runs, in completion order. One export runs at a time, outside the drain.
    private var exportQueue: [UUID] = []
    private var exportingSessionID: UUID?
    private var exportTask: Task<Void, Never>?

    public var autoExportActivityDidChange: (@MainActor () -> Void)?

    public init(
        effects: any SessionProcessingEffects,
        processor: any SessionProcessingExecuting,
        thermalMonitor: any ThermalMonitoring
    ) {
        self.effects = effects
        self.processor = processor
        self.thermalMonitor = thermalMonitor
        thermalObservation = thermalMonitor.observeChanges { [weak self] in
            self?.thermalConditionsDidChange()
        }
        effects.processingQueueDidChange(queue.snapshot)
    }

    public var isDraining: Bool { task != nil }
    /// An auto-export is queued or running.
    public var isExporting: Bool { !exportQueue.isEmpty || exportingSessionID != nil }
    public func isAutoExporting(sessionID: UUID) -> Bool {
        exportingSessionID == sessionID || exportQueue.contains(sessionID)
    }
    public var queueSnapshot: ProcessingQueueSnapshot { queue.snapshot }

    public func requestPause() {
        thermalRecoveryEnabled = false
        task?.cancel()
        let droppedExports = !exportQueue.isEmpty
        exportQueue.removeAll()
        exportTask?.cancel()
        if droppedExports { autoExportActivityDidChange?() }
    }

    public func beginStorageMaintenance() {
        queue.beginStorageMaintenance()
    }

    public func waitUntilIdle() async {
        while let pending = task ?? exportTask {
            await pending.value
        }
    }

    private func scheduleAutoExport(sessionID: UUID) {
        exportQueue.append(sessionID)
        startExportDrainIfIdle()
        autoExportActivityDidChange?()
    }

    private func startExportDrainIfIdle() {
        guard exportTask == nil, !exportQueue.isEmpty else { return }
        exportTask = Task { [weak self] in
            await self?.drainExports()
        }
    }

    /// Runs queued exports one at a time. Pause discards the old backlog but lets the current writer finish or stop;
    /// exports queued after pause wait for that writer to return. An interrupted export leaves only the staging folder
    /// the next export clears.
    private func drainExports() async {
        let effects = requiredEffects
        while !Task.isCancelled, !exportQueue.isEmpty {
            let sessionID = exportQueue.removeFirst()
            exportingSessionID = sessionID
            await effects.autoExportIfEnabled(sessionID: sessionID)
            exportingSessionID = nil
            autoExportActivityDidChange?()
        }
        exportTask = nil
        startExportDrainIfIdle()
    }

    /// Claims the stopped session until processing is synchronously enqueued.
    func claimStopHandoff(sessionID: UUID) {
        guard queue.claimReprocessing(sessionID) else {
            preconditionFailure("stopping session already has a processing admission claim")
        }
    }

    func releaseStopHandoff(sessionID: UUID) {
        queue.releaseReprocessing(sessionID)
    }

    /// Admits and enqueues a replacement without an await between the busy check and queue insertion.
    @discardableResult
    public func enqueueReprocess(sessionID: UUID) throws -> UUID {
        let effects = requiredEffects
        if effects.recordingSessionID == sessionID {
            throw SessionProcessingAdmissionError.busy("このセッションは録音中のため再処理できません")
        }
        if queue.isMaintainingStorage {
            throw SessionProcessingAdmissionError.busy("起動時の保存データの整理中は再処理できません")
        }
        if isAutoExporting(sessionID: sessionID) {
            throw SessionProcessingAdmissionError.busy("このセッションは書き出し中のため再処理できません")
        }
        if queue.containsProcessing(sessionID) {
            throw SessionProcessingAdmissionError.busy("このセッションは処理待ち・保留中または実行中のため再処理できません")
        }
        if effects.hasLiveProcessingWorker(sessionID: sessionID) {
            throw SessionProcessingAdmissionError.busy("このセッションのライブ文字起こし処理中は再処理できません")
        }
        guard let requestID = queue.enqueueAdmittedReplacement(sessionID: sessionID) else {
            throw SessionProcessingAdmissionError.busy("このセッションの再処理はすでに開始されています")
        }
        scheduleEnqueuedRequest(processesSession: true)
        return requestID
    }

    public func enqueue(_ request: SessionProcessingRequest) {
        enqueue(request.pending)
    }

    public func enqueue(_ request: PendingProcessing) {
        guard !request.isReplacement else {
            preconditionFailure("replacement requests must enter through reprocess admission")
        }
        enqueueAdmittedRequest(request)
    }

    private func enqueueAdmittedRequest(_ request: PendingProcessing) {
        guard !request.isReplacement else {
            preconditionFailure("replacement requests must enter through reprocess admission")
        }
        queue.enqueueOrdinary(request)
        scheduleEnqueuedRequest(processesSession: request.processesSession)
    }

    private func scheduleEnqueuedRequest(processesSession: Bool) {
        let effects = requiredEffects
        if !effects.pausesProcessing, processesSession {
            effects.prepareModels()
        }

        guard !effects.pausesProcessing, !queue.isMaintainingStorage else { return }
        if task != nil {
            effects.processingDidChange(.backlogged)
            return
        }
        startDrainIfIdle()
    }

    public func startDrainIfIdle() {
        let effects = requiredEffects
        guard task == nil,
              !effects.pausesProcessing,
              !queue.isMaintainingStorage else {
            return
        }
        thermalRecoveryEnabled = true
        task = Task { [weak self] in
            await self?.drainProcessingQueue()
        }
    }

    /// Thermal changes move cooled work to the front of `pending`, even while a request runs,
    /// so older work is not left behind the backlog. Paused work stays held.
    private func thermalConditionsDidChange() {
        if thermalRecoveryEnabled {
            resumeEndedInferenceHolds()
        }
    }

    private var currentHoldReason: InferenceHoldReason? {
        thermalMonitor.liveASRDecision == .suspendUntilCooled ? .thermal : nil
    }

    /// Holds a request that did not finish: for `inferenceReason`, or as `.paused` when it is nil.
    /// Cancellation and the app's pause are read here, right before the hold is published, and win:
    /// such a request waits for the explicit resume whatever inference condition also applied.
    /// The request must already have left `current`, so a queue count sees it once.
    private func hold(_ request: PendingProcessing, for inferenceReason: InferenceHoldReason?) {
        let effects = requiredEffects
        let reason: ProcessingHoldReason = if Task.isCancelled || effects.pausesProcessing {
            .paused
        } else {
            inferenceReason.map(ProcessingHoldReason.inference) ?? .paused
        }
        queue.hold(request, reason: reason)
        effects.processingDidChange(.held(queue.summary(
            for: request, holdReason: queue.completionHold(for: request.requestID)
        )))
        // A live failure reported while the request was decided would otherwise find it in no list.
        if liveFailureDuringAttempt == request.sessionID {
            liveFailureDuringAttempt = nil
            queue.wakeHeldProcessing(sessionID: request.sessionID)
        }
        // An inference hold can end while the request moves from current to held, before any observer
        // could see it held; then nothing would change again, so resume at once.
        if case .inference = reason, !Task.isCancelled, currentHoldReason == nil {
            resumeEndedInferenceHolds()
        }
    }

    /// A live worker reported a durable ASR failure: thermally held processing is decided again,
    /// because processing persists the failure without inference. While the request is being decided,
    /// the report is latched and applied when it is held.
    public func liveWorkerDidFail(sessionID: UUID) {
        let effects = requiredEffects
        if queue.currentSessionID == sessionID {
            liveFailureDuringAttempt = sessionID
            return
        }
        guard !effects.pausesProcessing,
              queue.wakeHeldProcessing(sessionID: sessionID) else { return }
        startDrainIfIdle()
    }

    /// The explicit resume: releases paused work and every inference hold whose condition has ended.
    public func resumeHeldProcessing() {
        resumeHeld(releasesPauses: true)
    }

    /// Releases everything `requestPause` stopped: paused work, model-held work whose models are ready, and thermal
    /// recovery. Call it once the cancelled drain has ended and `pausesProcessing` is false again.
    public func resumeAfterRequestedPause() {
        thermalRecoveryEnabled = true
        resumeHeldProcessing()
        resumeModelHeldProcessing()
        startDrainIfIdle()
    }

    /// Moves only the inference holds whose condition has ended; paused work waits for the explicit resume.
    private func resumeEndedInferenceHolds() {
        resumeHeld(releasesPauses: false)
    }

    private func resumeHeld(releasesPauses: Bool) {
        let effects = requiredEffects
        guard queue.resumeHeld(
            activeInferenceHold: currentHoldReason, releasesPauses: releasesPauses,
            pausesProcessing: effects.pausesProcessing
        ) else {
            return
        }
        effects.prepareModels()
        startDrainIfIdle()
    }

    private func holdForModels(_ request: PendingProcessing) {
        let effects = requiredEffects
        queue.holdForModels(request)
        effects.processingDidChange(.heldForModels(queue.summary(
            for: request, holdReason: .models
        )))
    }

    /// Called when the models become ready. The held work runs in its original order.
    public func resumeModelHeldProcessing() {
        let effects = requiredEffects
        guard queue.resumeModelHeld(
            modelsReady: effects.modelsReady,
            pausesProcessing: effects.pausesProcessing
        ) else {
            return
        }
        startDrainIfIdle()
    }

    public static func recoveryRequests(
        candidates: [RecoverableSession],
        recordingSessionID: UUID?,
        maintenanceFailures: [UUID: SessionMaintenanceIssue],
        occupiedSessionIDs: Set<UUID>
    ) -> [PendingProcessing] {
        candidates
            .filter { $0.manifest.sessionID != recordingSessionID }
            .filter { maintenanceFailures[$0.manifest.sessionID] == nil }
            .filter { !occupiedSessionIDs.contains($0.manifest.sessionID) }
            .compactMap { candidate in
                SessionRecoveryPlan(candidate.action)
                    .launchRecoveryRequest(sessionID: candidate.manifest.sessionID)
            }
    }

    public func recoverPendingSessions(
        effects recoveryEffects: any SessionRecoveryEffects,
        scan: @MainActor () throws -> SessionRecoveryScan,
        maintain: @Sendable (
            [SessionMaintenanceCandidate],
            @Sendable (Int) async -> Void
        ) async -> [UUID: SessionMaintenanceIssue]
    ) async {
        queue.beginStorageMaintenance()
        var recoveryClaims: Set<UUID> = []
        do {
            let recoveryScan = try scan()
            let maintenance = recoveryScan.maintenance.filter {
                $0.sessionID != recoveryEffects.recordingSessionID
            }
            recoveryClaims = Set(recoveryScan.candidates.map { $0.manifest.sessionID })
                .union(maintenance.map(\.sessionID))
            queue.claimRecovery(recoveryClaims)

            let previousStatus = recoveryEffects.recoveryStatusSnapshot
            let maintenanceCount = maintenance.count
            let effects = recoveryEffects
            let maintenanceFailures = await maintain(maintenance) { _ in
                await MainActor.run {
                    effects.recoveryDidChange(.maintenanceStarted(maintenanceCount))
                }
            }

            // Re-scan before admitting recovery: a generation changed since the initial scan invalidates its plan.
            let reconciledScan = try scan()
            let reconciledByID = Dictionary(
                uniqueKeysWithValues: reconciledScan.candidates.map { ($0.manifest.sessionID, $0) }
            )
            let unchangedCandidates = recoveryScan.candidates.filter { scanned in
                guard let current = reconciledByID[scanned.manifest.sessionID] else { return false }
                return scanned.generationID == current.generationID && scanned.action == current.action
            }
            var occupiedSessionIDs = Set(unchangedCandidates.compactMap { candidate -> UUID? in
                let sessionID = candidate.manifest.sessionID
                return queue.containsQueuedWork(sessionID)
                    || requiredEffects.hasLiveProcessingWorker(sessionID: sessionID)
                    ? sessionID : nil
            })
            if let recordingSessionID = recoveryEffects.recordingSessionID {
                occupiedSessionIDs.insert(recordingSessionID)
            }
            let recoveries = Self.recoveryRequests(
                candidates: unchangedCandidates,
                recordingSessionID: recoveryEffects.recordingSessionID,
                maintenanceFailures: maintenanceFailures,
                occupiedSessionIDs: occupiedSessionIDs
            )
            if !recoveries.isEmpty {
                recoveryEffects.recoveryDidChange(.recovering(recoveries.count))
            }
            for recovery in recoveries {
                enqueue(recovery)
            }

            if !maintenance.isEmpty {
                recoveryEffects.recoveryDidChange(
                    .maintenanceFinished(count: maintenance.count, previous: previousStatus)
                )
            }
            // Recovery requests are already queued while the maintenance gate remains closed.
            let compactedSessions = maintenance.filter {
                $0.maintenance == .compactRecording && maintenanceFailures[$0.sessionID] == nil
            }
            if !compactedSessions.isEmpty {
                // Auto-export re-reads the stale catalog before resolving each compacted source.
                requiredEffects.refreshSavedSessions()
            }
            for item in compactedSessions {
                guard !Task.isCancelled else { break }
                scheduleAutoExport(sessionID: item.sessionID)
            }

            queue.releaseRecovery(recoveryClaims)
            recoveryClaims = []
            queue.endStorageMaintenance()
            if !queue.pending.isEmpty {
                startDrainIfIdle()
            }

            if !reconciledScan.failures.isEmpty || !maintenanceFailures.isEmpty {
                recoveryEffects.recoveryDidChange(
                    .reportedFailures(
                        scanFailures: reconciledScan.failures,
                        maintenanceFailures: maintenanceFailures,
                        hasRecoveries: !recoveries.isEmpty
                    )
                )
            }
        } catch {
            queue.releaseRecovery(recoveryClaims)
            queue.endStorageMaintenance()
            recoveryEffects.recoveryDidChange(.failed(error.localizedDescription))
            if !queue.pending.isEmpty {
                startDrainIfIdle()
            }
        }
    }

    public func retryDeferredDecisions(
        effects recoveryEffects: any SessionRecoveryEffects,
        scan: @MainActor () throws -> SessionRecoveryScan
    ) async {
        do {
            let candidates = try scan().candidates
            let requests = candidates.compactMap {
                SessionRecoveryPlan($0.action).decisionRetryRequest(sessionID: $0.manifest.sessionID)
            }
            for request in requests {
                let sessionID = request.sessionID
                guard recoveryEffects.recordingSessionID != sessionID,
                      !queue.containsProcessing(sessionID),
                      !isAutoExporting(sessionID: sessionID),
                      !requiredEffects.hasLiveProcessingWorker(sessionID: sessionID) else {
                    continue
                }
                enqueue(request)
            }
            if requests.isEmpty {
                recoveryEffects.recoveryDidChange(.retryEmpty)
            }
        } catch {
            recoveryEffects.recoveryDidChange(.retryFailed(error.localizedDescription))
        }
    }

    private func hasUnresolvedASRFailure(sessionID: UUID) async -> Bool {
        do {
            return try await processor.hasUnresolvedASRFailure(sessionID: sessionID)
        } catch {
            // Unknown is not a failure: the holds decide. Processing opens a SessionWriter, which
            // truncates a torn tail before it reads the log, or reports the read error.
            return false
        }
    }

    /// The stored side of the shared per-segment gate: serious paces, critical pauses.
    private func pauseReasonBeforeSegment(at point: InferenceGatePoint) async throws -> InferenceHoldReason? {
        try await thermalMonitor.inferenceGate(at: point, sleep: { try await Task.sleep(for: $0) })
    }

    private func discardLiveWorker(sessionID: UUID) async {
        await processor.cancelLiveTranscription(sessionID: sessionID)
        requiredEffects.cleanupLiveASRState(sessionID: sessionID)
    }

    private var requiredEffects: any SessionProcessingEffects {
        guard let effects else {
            preconditionFailure("セッション処理の効果提供元が解放されています")
        }
        return effects
    }

    private func drainProcessingQueue() async {
        let effects = requiredEffects
        await effects.awaitIdleRelease()
        while !effects.pausesProcessing,
              !Task.isCancelled,
              let request = queue.dequeue() {
            liveFailureDuringAttempt = nil
            let requestSessionID = request.sessionID
            var begun = false
            // Thermal holds at dequeue and keeps the live worker: a drain that waits for cooling would block the queue.
            // A durable ASR failure is the exception: processing persists it as failed without inference. The request
            // is current while the probe awaits, so a queue count sees it once.
            if request.processesSession, currentHoldReason == .thermal {
                queue.begin(request)
                begun = true
                var knownFailure = false
                if case .process(_, let sessionID, let policy) = request,
                   !policy.isReplacement || policy.replacementGeneration != .notOpened {
                    knownFailure = await hasUnresolvedASRFailure(sessionID: sessionID)
                }
                if !knownFailure, currentHoldReason == .thermal {
                    queue.completeCurrent()
                    hold(request, for: .thermal)
                    continue
                }
            }
            if !begun { queue.begin(request) }
            effects.processingDidChange(.began(queue.summary(for: request, holdReason: nil)))

            let statusHandler = effects.processingStatusHandler(sessionID: requestSessionID)
            let updateHandler = effects.processingUpdateHandler(sessionID: requestSessionID)
            let shouldPause: NativeSessionProcessor.PauseCheck = { [self] point in
                try await pauseReasonBeforeSegment(at: point)
            }

            var processingResult: SessionProcessingResult?
            var isCurrent = true
            switch request {
            case .process(_, let sessionID, let metadataPolicy):
                // Stop is a drain: a recording's live worker is finished in place, any other input is reopened.
                let drainOutcome = await effects.waitForLiveASRDrain(sessionID: sessionID)
                if let failure = effects.liveASRFailure(sessionID: sessionID) {
                    effects.processingDidChange(.liveFailed(failure))
                }
                // Admission is decided once, here, after the drain. A durable ASR failure comes first:
                // processing persists it and reports failed, so no hold hides it.
                var knownFailure = false
                if !metadataPolicy.isReplacement || metadataPolicy.replacementGeneration != .notOpened {
                    knownFailure = await hasUnresolvedASRFailure(sessionID: sessionID)
                }
                // A held request moves from current to its hold list in one step before live-worker cleanup
                // awaits: a thermal-resume callback during cleanup finds it there, and it is never counted twice.
                let stopped = Task.isCancelled || effects.pausesProcessing
                // Heat that rose after dequeue parks the request with its live worker, which waits for cooling.
                let keepsWorker = drainOutcome == .suspendedForCooling && !stopped
                if !knownFailure, !stopped, !keepsWorker, !effects.modelsReady {
                    // Waiting for the models is not an outcome: the request finishes when it really runs.
                    queue.completeCurrent()
                    holdForModels(request)
                    await discardLiveWorker(sessionID: sessionID)
                    effects.refreshSavedSessions()
                    continue
                }
                if !knownFailure, stopped || keepsWorker {
                    queue.completeCurrent()
                    isCurrent = false
                    // A pause wins: it waits for the explicit resume even while an inference hold applies too.
                    let reason = keepsWorker ? InferenceHoldReason.thermal : nil
                    hold(request, for: reason)
                    processingResult = SessionProcessingResult(
                        disposition: .paused, metrics: nil, message: reason?.processingExplanation,
                        noSpeech: false, replacementGeneration: metadataPolicy.replacementGeneration
                    )
                    if let reason { await statusHandler(.paused(reason)) }
                    if !keepsWorker { await discardLiveWorker(sessionID: sessionID) }
                } else {
                    let result = await processor.processSession(
                        sessionID: sessionID,
                        pacingMode: .normal,
                        shouldPause: shouldPause,
                        onPhase: { _ in },
                        metadataPolicy: metadataPolicy,
                        onStatus: statusHandler,
                        onUpdate: updateHandler,
                        onGenerationOpened: { generationID in
                            effects.processingGenerationDidOpen(
                                sessionID: sessionID, generationID: generationID
                            )
                        }
                    )
                    effects.cleanupLiveASRState(sessionID: sessionID)
                    if result.disposition == .paused {
                        queue.completeCurrent()
                        isCurrent = false
                        hold(request, for: result.pauseReason)
                    } else {
                        queue.releaseReprocessing(sessionID)
                    }
                    processingResult = result
                }
                effects.refreshSavedSessions()
            case .retryContentPriority(_, let sessionID, let boundarySegments, let clauses):
                if Task.isCancelled || effects.pausesProcessing {
                    queue.completeCurrent()
                    isCurrent = false
                    hold(request, for: nil)
                    processingResult = SessionProcessingResult(
                        disposition: .paused,
                        metrics: nil,
                        message: nil,
                        noSpeech: false,
                        replacementGeneration: .notOpened
                    )
                } else {
                    let result = await processor.retryContentPrioritySession(
                        sessionID: sessionID,
                        boundarySegments: boundarySegments,
                        clauses: clauses,
                        onStatus: statusHandler,
                        onUpdate: updateHandler
                    )
                    switch result.disposition {
                    case .failed:
                        // Durable terminal retry outcomes win over a late pause or cancellation.
                        processingResult = result
                    case .completed:
                        // A successful retry has no processing, so it cannot trigger auto-export.
                        processingResult = nil
                    case .paused:
                        queue.completeCurrent()
                        isCurrent = false
                        hold(request, for: result.pauseReason)
                        processingResult = result
                    }
                    effects.refreshSavedSessions()
                }
            }

            effects.processingDidChange(.finished(queue.summary(
                for: request, holdReason: queue.completionHold(for: request.requestID)
            ), processingResult))
            if !queue.pending.isEmpty {
                effects.processingDidChange(.next)
            }
            if processingResult?.disposition == .completed,
               !Task.isCancelled,
               !effects.pausesProcessing {
                scheduleAutoExport(sessionID: requestSessionID)
            }
            if isCurrent { queue.completeCurrent(terminal: true) }
        }

        effects.processingDidChange(.willFinishDrain)
        task = nil
        effects.processingDidChange(.drained)
        if !Task.isCancelled,
           !effects.pausesProcessing,
           currentHoldReason == nil,
           !queue.held.isEmpty {
            resumeEndedInferenceHolds()
        }
    }
}
