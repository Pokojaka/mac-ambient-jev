import AppKit
import AVFoundation
import Combine
import Dispatch
import Foundation
import MacAmbientJevAppleSupport
import MacAmbientJevCore
import MacAmbientJevCapture
import MacAmbientJevRuntime
import MacAmbientJevPipeline
import UniformTypeIdentifiers

typealias LiveVADFactory = @MainActor (
    _ processingDirectory: URL, _ initialCheckpoint: AudioCheckpoint, _ measureMicInputLevels: Bool, _ sessionURL: URL,
    _ segmentationRunID: String
) async throws -> any LiveVADProcessing

/// Whether the Mac computes speech recognition on the GPU. The app reads it once, when it starts.
enum ASRComputePreference {
    static let key = "asr.usesGPU"
    static let initialValue = false

    static func register(in defaults: UserDefaults) {
        defaults.register(defaults: [key: initialValue])
    }

    static func read(from defaults: UserDefaults) throws(ASRComputePreferenceError) -> MacASRCompute {
        guard let usesGPU = defaults.object(forKey: key) as? Bool else {
            throw .unreadable
        }
        return usesGPU ? .gpu : .cpu
    }
}

enum ASRComputePreferenceError: LocalizedError {
    case unreadable

    var errorDescription: String? {
        "音声認識に GPU を使う設定（\(ASRComputePreference.key)）を読み込めません"
    }
}

enum MicInputVolumePreference {
    static let key = "capture.automaticMicInputVolume"
    static let initialValue = true

    static func register(in defaults: UserDefaults) {
        defaults.register(defaults: [key: initialValue])
    }

    static func read(from defaults: UserDefaults) throws(MicInputVolumePreferenceError) -> Bool {
        guard let value = defaults.object(forKey: key) as? Bool else {
            throw .unreadable
        }
        return value
    }
}

enum MicInputVolumePreferenceError: LocalizedError {
    case unreadable

    var errorDescription: String? {
        "マイクの入力音量を自動調整する設定を読み込めません。設定の「マイク録音テスト」で切り替え直してください"
    }
}

@MainActor
protocol AppCaptureEngine {
    func start(
        sessionID: UUID,
        source: CaptureSource,
        onFailure: @escaping @MainActor @Sendable (String) -> Void,
        onWarning: @escaping @MainActor @Sendable (String) -> Void,
        onPermissionWaiting: @escaping @MainActor @Sendable () -> Void,
        onDropouts: @escaping @MainActor @Sendable (UInt64) -> Void,
        onSilenceChanged: @escaping @MainActor @Sendable (Bool) -> Void
    ) async throws
    func cancelStarting()
    func committedCheckpoint() async throws -> AudioCheckpoint
    func stop() async throws -> AudioCaptureStopResult
    func terminate()
    func configureMicInputVolume(
        automaticAdjustmentEnabled: Bool,
        onStatus: @escaping @MainActor @Sendable (UUID, MicInputStatus) -> Void
    )
    func consumeMicSpeechLevels(_ windows: [MicLevelWindow], sessionID: UUID)
    func micSpeechMonitoringUnavailable(sessionID: UUID)
}

extension AudioCaptureEngine: AppCaptureEngine {}

final class TerminationObservation {
    private let token: NSObjectProtocol
    private let center: NotificationCenter

    init(center: NotificationCenter, onTermination: @escaping @Sendable () -> Void) {
        self.center = center
        token = center.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in onTermination() }
    }

    deinit { center.removeObserver(token) }
}

@MainActor
final class AppState: ObservableObject {
    enum StatusTone: Equatable {
        case neutral
        case recording
        case warning
        case error
    }

    @Published var statusText = UserFacingStatus.idle.text
    @Published var statusTone: StatusTone = .neutral
    @Published var recording = RecordingLifecycle()
    var recordingPhase: RecordingPhase { recording.phase }
    @Published var captureSource: CaptureSource = .microphone
    @Published var captureWarningText: String?
    /// Live input-level status of the current microphone recording. Only failures outlive the recording.
    @Published var micInputStatus: MicInputStatus?
    @Published var isMicrophoneSilent = false
    @Published var dropoutCount: UInt64 = 0
    @Published var modelPreparation: ModelPreparationStatus
    @Published var processingState: ProcessingState = .idle
    @Published var processingStatusText: String?
    @Published private(set) var processingQueue = ProcessingQueueSnapshot.empty
    @Published var savedSessionOperations = SavedSessionOperations()

    func processingQueueDidChange(_ snapshot: ProcessingQueueSnapshot) {
        processingQueue = snapshot
    }
    @Published var exportDirectoryPath: String?
    @Published var exportDestinationMessage: String?
    /// The latest probe of a session's export folder that could not reach the destination. It is shown for that
    /// session only and never stands in for an export state, so the next probe checks the destination again.
    @Published var exportProbeFailures: [UUID: String] = [:]
    @Published var sessionsRootMessage: String?

    var savedSessions: [SavedSessionSummary] { savedSessionOperations.sessions }
    var selectedSavedSessionURL: URL? { savedSessionOperations.selectedSessionURL }
    var sessionExports: [UUID: SessionExportState] {
        var exports = savedSessionOperations.exports
        for summary in savedSessions {
            guard case .readable(let session) = summary, isSessionExporting(session.sessionID) else { continue }
            exports[session.sessionID] = .exporting
        }
        return exports
    }

    let transcriptViewModel = LiveTranscriptViewModel()
    let liveTranscription = LiveTranscriptionState()
    let decisionUsageCounter: DecisionUsageCounter

    let paths: AppPaths
    let exportDestination: ExportDestinationStore
    let captureEngine: any AppCaptureEngine
    let decisionProviderFactory: DecisionProviderFactory
    let sessionProcessor: NativeSessionProcessor
    // Device-rate disk requirements and the in-recording floor are enforced by AudioCaptureEngine.
    let microphoneAccess: @MainActor () async -> Bool
    private let processingDisabled: Bool
    var pausesProcessing: Bool { processingDisabled || isStoppingForQuit }
    @Published var isStoppingForQuit = false
    let userDefaults: UserDefaults
    let makeLiveVADSession: LiveVADFactory
    let thermalMonitor: any ThermalMonitoring
    let liveTranscriptionSleep: @MainActor (Duration) async throws -> Void

    var recordingSessionID: UUID? { recording.sessionID }
    /// Set only while the current recording captures the microphone.
    var micInputSessionID: UUID?
    /// The automatic-adjustment preference read for the recording that is starting.
    var micInputVolumeAutomaticForStart: Bool?
    var displayedSessionID: UUID? { didSet { updateProcessingRemaining() } }
    var processingSessionID: UUID? { didSet { updateProcessingRemaining() } }

    private func updateProcessingRemaining() {
        transcriptViewModel.setProcessingRemaining(
            processingSessionID != nil && processingSessionID == displayedSessionID
        )
    }

    func clearProcessingSession(_ sessionID: UUID) {
        if processingSessionID == sessionID {
            processingSessionID = nil
        }
    }
    lazy var processingCoordinator: SessionProcessingCoordinator = {
        let coordinator = SessionProcessingCoordinator(
            effects: self,
            processor: sessionProcessor,
            thermalMonitor: thermalMonitor
        )
        coordinator.autoExportActivityDidChange = { [weak self] in self?.objectWillChange.send() }
        return coordinator
    }()
    lazy var liveCoordinator: LiveTranscriptionCoordinator = LiveTranscriptionCoordinator(
        state: liveTranscription,
        effects: self,
        processor: sessionProcessor,
        thermalMonitor: thermalMonitor,
        sleep: liveTranscriptionSleep
    )
    let modelPreparer: ModelPreparer
    let modelProvisioning: any ModelProvisioning
    var idleReleaseTask: Task<Void, Never>?
    var failureStopTask: Task<Void, Never>?
    var exportTasks: [UUID: Task<Void, Never>] = [:]
    var startupMaintenanceTask: Task<Void, Never>?
    var terminationObserver: TerminationObservation?
    /// The failure message of the last recording that could not be saved, cleared when a stop for quit begins.
    var lastRecordingFailureMessage: String?

    init(
        paths: AppPaths,
        captureEngine: any AppCaptureEngine,
        microphoneAccess: @escaping @MainActor () async -> Bool,
        pausesProcessing: Bool,
        userDefaults: UserDefaults,
        engines: SessionProcessingEngines,
        modelProvisioning: any ModelProvisioning,
        makeLiveVADSession: @escaping LiveVADFactory,
        thermalMonitor: any ThermalMonitoring,
        liveTranscriptionSleep: @escaping @MainActor (Duration) async throws -> Void,
        makeDecisions: (@Sendable (AppPaths, DecisionUsageCounter) -> NativeSessionProcessor.DecisionCoordinatorFactory)? = nil
    ) {
        let decisionUsageCounter = DecisionUsageCounter()
        let decisionProviderFactory = DecisionProviderFactory(
            usageCounter: decisionUsageCounter,
            loadProvider: {
                let tagger = try LocalClauseTagger(modelDirectory: LocalClauseTagger.bundledModelDirectory())
                return LoadedDecisionProvider(provider: tagger, identity: tagger.identity)
            }
        )

        self.paths = paths
        self.modelProvisioning = modelProvisioning
        let modelPreparer = ModelPreparer(provisioning: modelProvisioning, asr: engines.asr)
        self.modelPreparer = modelPreparer
        self.modelPreparation = modelPreparer.status
        self.decisionUsageCounter = decisionUsageCounter
        self.captureEngine = captureEngine
        self.microphoneAccess = microphoneAccess
        self.processingDisabled = pausesProcessing
        self.userDefaults = userDefaults
        self.exportDestination = ExportDestinationStore(defaults: userDefaults)
        self.makeLiveVADSession = makeLiveVADSession
        self.thermalMonitor = thermalMonitor
        self.liveTranscriptionSleep = liveTranscriptionSleep
        self.decisionProviderFactory = decisionProviderFactory

        let makeDecisionCoordinator: NativeSessionProcessor.DecisionCoordinatorFactory
        if let makeDecisions {
            makeDecisionCoordinator = makeDecisions(paths, decisionUsageCounter)
        } else {
            makeDecisionCoordinator = { try decisionProviderFactory.makeCoordinator() }
        }
        self.sessionProcessor = NativeSessionProcessor(
            paths: paths,
            engines: engines,
            audioHandling: SessionProcessingAudio(timelineBuilder: AudioFileTimelineBuilder()),
            contentPriority: .localTagger(makeDecisionCoordinator, usageCounter: decisionUsageCounter),
            sleep: { try await Task.sleep(for: $0) }
        )
        self.exportDirectoryPath = exportDestination.path
        modelPreparer.onChange = { [weak self] status in self?.modelPreparationDidChange(status) }
        terminationObserver = TerminationObservation(center: .default) { [weak self] in
            MainActor.assumeIsolated { self?.terminateCapture() }
        }
        processingQueue = processingCoordinator.queueSnapshot
        if !pausesProcessing {
            processingCoordinator.beginStorageMaintenance()
            startupMaintenanceTask = Task { [weak self] in
                guard let self else { return }
                await self.processingCoordinator.recoverPendingSessions(
                    effects: self,
                    scan: {
                        try SessionRecoveryScanner(sessionsRoot: self.paths.sessionsRoot).pendingSessionsRepairingTornTails()
                    },
                    maintain: { items, willMaintain in
                        await SessionStorageMaintainer.maintain(items, willMaintain: willMaintain)
                    }
                )
            }
        }
    }

    var isRecording: Bool {
        recordingPhase == .recording
    }

    var isBusy: Bool {
        switch recordingPhase {
        case .requestingPermission, .starting, .stopping, .importing:
            true
        case .idle, .recording:
            false
        }
    }

    var isProcessing: Bool {
        switch processingState {
        case .running, .backlogged:
            true
        case .idle, .complete, .partialFailure:
            false
        }
    }

    /// Work a quit would interrupt: a recording, an import, processing, or an active export.
    var quitActivities: [QuitActivity] {
        var activities = QuitPolicy.activities(
            recordingPhase: recordingPhase,
            hasProcessing: processingCoordinator.isDraining || !processingQueue.pending.isEmpty
        )
        if processingCoordinator.isExporting || savedSessionOperations.hasActiveExport {
            activities.append(.exporting)
        }
        return activities
    }

    var queuedProcessingSessionIDs: Set<UUID> {
        processingQueue.sessionIDs.union(liveCoordinator.processingWorkerSessionIDs)
    }
}
