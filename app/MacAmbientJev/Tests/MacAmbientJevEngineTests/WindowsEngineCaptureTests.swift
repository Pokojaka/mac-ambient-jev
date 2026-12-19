import Foundation
import Testing
import MacAmbientJevCore
import MacAmbientJevEngineHost
import MacAmbientJevEngineProtocol
import MacAmbientJevPipeline
import MacAmbientJevTestSupport
import MacAmbientJevWindowsSupport
@testable import MacAmbientJevEngine

@Suite(.timeLimit(.minutes(10))) @MainActor struct WindowsEngineCaptureTests {
    @Test(arguments: [false, true])
    func stopResultReflectsCapturedMissingPackets(hasMissingPacket: Bool) async throws {
        let (root, sessionID, sessionURL) = try makeSession()
        defer { removeSessionRoot(root) }

        let device = WindowsEngineCaptureTestDevice()
        let factory = WindowsEngineCaptureTestFactory(device: device)
        let engine = WindowsEngineCapture(
            factory: factory,
            clock: WindowsEngineCaptureTestClock(),
            qpc100ns: { 10_000_000 },
            automaticPolling: false
        )
        let callbackProbe = WindowsEngineCaptureDropoutProbe()
        let callbacks = EngineCaptureCallbacks(
            onFailure: { _ in },
            onWarning: { _ in },
            onDropouts: { callbackProbe.record($0) },
            onSilenceChanged: { _ in },
            onDeviceWaitingChanged: { _ in },
            onDeviceLost: { _ in }
        )
        let capture = try await engine.startCapture(
            sessionID: sessionID,
            sessionURL: sessionURL,
            source: .microphone,
            device: .default,
            callbacks: callbacks
        )

        do {
            if hasMissingPacket {
                device.sendPacketAfterMissingCallback()
            }
            let session = try #require(capture as? WindowsEngineCaptureSession)
            await session.capture.poll()
            if hasMissingPacket {
                try await callbackProbe.changes.wait("Windows capture dropout callback") {
                    callbackProbe.counts.contains { $0 > 0 }
                }
            }
            #expect(callbackProbe.counts.contains { $0 > 0 } == hasMissingPacket)
            _ = try await capture.committedCheckpoint()
        } catch {
            _ = try? await capture.stop()
            throw error
        }

        let result = try await capture.stop()
        let expectedGaps = hasMissingPacket
            ? [AudioGapEvent(startFrame: 512, frameCount: 512, reason: .missingCallback)]
            : []
        #expect(result.checkpoint.gapEvents == expectedGaps)
        #expect(result.checkpoint.committedFrames == (hasMissingPacket ? 1_536 : 512))
        #expect(result.didOverflow == hasMissingPacket)
        #expect(result.dropoutCount == UInt64(expectedGaps.count))
        #expect(result.gapCount == expectedGaps.count)
        #expect(result.totalGapFrames == (hasMissingPacket ? 512 : 0))
        #expect(result.writerFailure == nil)
        #expect(result.systemAudioReleaseFailure == nil)
    }

    @Test func microphoneAccessDeniedFailsStartWithSettingsGuidance() async throws {
        let (root, sessionID, sessionURL) = try makeSession()
        defer { removeSessionRoot(root) }

        let engine = WindowsEngineCapture(
            factory: WindowsEngineCaptureDeniedFactory(),
            clock: WindowsEngineCaptureTestClock(),
            qpc100ns: { 10_000_000 },
            automaticPolling: false
        )
        let callbacks = EngineCaptureCallbacks(
            onFailure: { _ in },
            onWarning: { _ in },
            onDropouts: { _ in },
            onSilenceChanged: { _ in },
            onDeviceWaitingChanged: { _ in },
            onDeviceLost: { _ in }
        )
        do {
            _ = try await engine.startCapture(
                sessionID: sessionID,
                sessionURL: sessionURL,
                source: .microphone,
                device: .default,
                callbacks: callbacks
            )
            Issue.record("Expected a denied microphone to fail the start")
        } catch let error as EngineAdapterError {
            #expect(error.code == .captureFailure)
            #expect(error.recoveryAction == .retry)
            #expect(error.message == "マイクへのアクセスが許可されていません。Windows の［設定］→［プライバシーとセキュリティ］→［マイク］で「マイク アクセス」と「デスクトップ アプリにマイクへのアクセスを許可する」をオンにしてから、もう一度録音を開始してください。")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func nativeOpenFailureFailsStartWithJapaneseGuidanceAndKeepsTheNativeCodeInDetails() async throws {
        let (root, sessionID, sessionURL) = try makeSession()
        defer { removeSessionRoot(root) }

        let native = WindowsCaptureAdapterError.native(operation: "mja_capture_open", code: -401)
        let engine = WindowsEngineCapture(
            factory: WindowsEngineCaptureOpenFailureFactory(error: native),
            clock: WindowsEngineCaptureTestClock(),
            qpc100ns: { 10_000_000 },
            automaticPolling: false
        )
        do {
            _ = try await engine.startCapture(
                sessionID: sessionID, sessionURL: sessionURL, source: .microphone, device: .default,
                callbacks: Self.ignoringCallbacks
            )
            Issue.record("Expected a native open failure to fail the start")
        } catch let error as EngineAdapterError {
            #expect(error == WindowsEngineCapture.startFailedError(native))
            #expect(error.code == .captureFailure)
            #expect(error.recoveryAction == .selectDevice)
            #expect(!error.message.contains("Multiple capture errors"))
            #expect(!error.message.contains("mja_capture_open"))
            #expect(error.details.map(\.message) == [native.localizedDescription])
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func missingFirstBufferFailsStartWithTheTypedNoAudioError() async throws {
        let (root, sessionID, sessionURL) = try makeSession()
        defer { removeSessionRoot(root) }

        let engine = WindowsEngineCapture(
            factory: WindowsEngineCaptureSilentFactory(),
            clock: WindowsEngineCaptureSteppingClock(),
            qpc100ns: { 10_000_000 },
            automaticPolling: false
        )
        do {
            _ = try await engine.startCapture(
                sessionID: sessionID, sessionURL: sessionURL, source: .microphone, device: .default,
                callbacks: Self.ignoringCallbacks
            )
            Issue.record("Expected a start without audio to fail")
        } catch AudioCaptureEngineError.noAudioCaptured {
        } catch {
            Issue.record("Expected the typed no-audio error, got \(error)")
        }
    }

    private static let ignoringCallbacks = EngineCaptureCallbacks(
        onFailure: { _ in },
        onWarning: { _ in },
        onDropouts: { _ in },
        onSilenceChanged: { _ in },
        onDeviceWaitingChanged: { _ in },
        onDeviceLost: { _ in }
    )

    @Test(arguments: [nil, .overflow, .missingCallback, .invalidBuffer, .stopTail] as [AudioGapReason?])
    func didOverflowReflectsAnyCheckpointGap(reason: AudioGapReason?) throws {
        let gaps = reason.map { [gap($0, frames: 11)] } ?? []
        let checkpoint = checkpoint(gaps: gaps)
        let result = try WindowsEngineCaptureSession.stopResult(
            WindowsCaptureStopResult(
                checkpoint: checkpoint,
                healthyPrefixOnly: false,
                errors: []
            )
        )

        #expect(result.checkpoint == checkpoint)
        #expect(result.didOverflow == (reason != nil))
        #expect(result.dropoutCount == UInt64(gaps.count))
        #expect(result.gapCount == gaps.count)
        #expect(result.totalGapFrames == (reason == nil ? 0 : 11))
        #expect(result.writerFailure == nil)
        #expect(result.systemAudioReleaseFailure == nil)
    }

    @Test func healthyPrefixMapsWriterDiagnosticsAndCheckpointStatistics() throws {
        let checkpoint = checkpoint(gaps: [
            gap(.overflow, frames: 7),
            gap(.missingCallback, frames: 11)
        ])
        let result = try WindowsEngineCaptureSession.stopResult(
            WindowsCaptureStopResult(
                checkpoint: checkpoint,
                healthyPrefixOnly: true,
                errors: ["writer append failed", "writer finish failed"]
            )
        )

        #expect(result.checkpoint == checkpoint)
        #expect(result.didOverflow)
        #expect(result.dropoutCount == 2)
        #expect(result.gapCount == 2)
        #expect(result.totalGapFrames == 18)
        #expect(!result.sleepAssertionHeld)
        #expect(result.writerFailure == "writer append failed; writer finish failed")
        #expect(result.systemAudioReleaseFailure == nil)
    }

    @Test func healthyPrefixWithoutErrorsIsRejectedAsCaptureFailure() {
        do {
            _ = try WindowsEngineCaptureSession.stopResult(
                WindowsCaptureStopResult(
                    checkpoint: checkpoint(gaps: []),
                    healthyPrefixOnly: true,
                    errors: []
                )
            )
            Issue.record("Expected a healthy-prefix result without diagnostics to fail")
        } catch let error as EngineAdapterError {
            #expect(error.code == .captureFailure)
            #expect(error.details.isEmpty)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func checkpointAbsenceIsRejectedWithStopErrorDetails() {
        do {
            _ = try WindowsEngineCaptureSession.stopResult(
                WindowsCaptureStopResult(
                    checkpoint: nil,
                    healthyPrefixOnly: false,
                    errors: ["native stop failed"]
                )
            )
            Issue.record("Expected a missing checkpoint to fail")
        } catch let error as EngineAdapterError {
            #expect(error.code == .captureFailure)
            #expect(error.details.map(\.message) == ["native stop failed"])
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func cleanupErrorDetailsRemainAvailable() throws {
        let result = try WindowsEngineCaptureSession.stopResult(
            WindowsCaptureStopResult(
                checkpoint: checkpoint(gaps: []),
                healthyPrefixOnly: false,
                errors: ["capture device release failed"]
            )
        )

        #expect(result.writerFailure == nil)
        #expect(result.systemAudioReleaseFailure == "capture device release failed")
    }
}

private func makeSession() throws -> (root: URL, sessionID: UUID, sessionURL: URL) {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "WindowsEngineCapture-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let paths = AppPaths(
        applicationSupportURL: root.appending(path: "support", directoryHint: .isDirectory),
        cacheURL: root.appending(path: "cache", directoryHint: .isDirectory),
        sessionsRootOverride: root.appending(path: "sessions", directoryHint: .isDirectory)
    )
    let sessionID = UUID()
    let sessionURL = try SessionBootstrapper(fileManager: .default).createSession(
        paths: paths,
        sessionID: sessionID,
        source: .recording(.microphone),
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        timeZone: TimeZone(secondsFromGMT: 0)!
    )
    return (root, sessionID, sessionURL)
}

private func removeSessionRoot(_ root: URL) {
    let temporaryDirectory = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
    let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
    precondition(resolvedRoot.deletingLastPathComponent() == temporaryDirectory)
    precondition(resolvedRoot.lastPathComponent.hasPrefix("WindowsEngineCapture-"))
    try? FileManager.default.removeItem(at: resolvedRoot)
}

private func checkpoint(gaps: [AudioGapEvent]) -> AudioCheckpoint {
    AudioCheckpoint(
        committedFrames: 48_000,
        sampleRate: 16_000,
        channelCount: 1,
        sampleFormat: .float32LE,
        chunkFiles: ["00000000.caf"],
        chunkFrameCounts: [48_000],
        gapEvents: gaps
    )
}

private func gap(_ reason: AudioGapReason, frames: Int64) -> AudioGapEvent {
    AudioGapEvent(startFrame: 0, frameCount: frames, reason: reason)
}

@MainActor
private final class WindowsEngineCaptureDropoutProbe {
    let changes = ChangeSignal()
    private(set) var counts: [UInt64] = []

    func record(_ count: UInt64) {
        counts.append(count)
        changes.signal()
    }
}

private struct WindowsEngineCaptureTestClock: CaptureClock {
    func now() -> TimeInterval { 100 }
}

@MainActor
private final class WindowsEngineCaptureTestDevice: WindowsCaptureDevice {
    private static let packetFrameCount = 512
    private static let qpcUnitsPerSecond: UInt64 = 10_000_000

    let endpointID = "engine-test-endpoint"
    let sampleRate = 16_000.0
    let channels = 1
    private var ingress: WindowsCaptureIngress?
    private var firstPacketQPC100ns: UInt64?
    private var isFenced = false

    func start(ingress: WindowsCaptureIngress) throws {
        guard self.ingress == nil, !isFenced else {
            throw WindowsCaptureAdapterError.invalidConfiguration("test capture device started more than once")
        }
        let qpc: UInt64 = 10_000_000
        firstPacketQPC100ns = qpc
        self.ingress = ingress
        let samples = [Float](repeating: 0.25, count: Self.packetFrameCount)
        samples.withUnsafeBufferPointer { buffer in
            ingress.receive(WindowsCapturePacket(
                samples: UnsafePointer(buffer.baseAddress!),
                frameCount: buffer.count,
                channels: channels,
                sampleRate: sampleRate,
                flags: 0,
                devicePosition: 0,
                qpc100ns: qpc,
                readQPC100ns: qpc,
                packetOffset: 0,
                packetFrames: buffer.count
            ))
        }
    }

    func sendPacketAfterMissingCallback() {
        guard !isFenced, let ingress, let firstPacketQPC100ns else {
            preconditionFailure("test capture device must be running before emitting a gap")
        }
        // Skip a whole callback, then resume valid PCM with matching device/QPC positions.
        let startFrame = 2 * Self.packetFrameCount
        let delta = UInt64(
            (Double(startFrame) * Double(Self.qpcUnitsPerSecond) / sampleRate).rounded()
        )
        let (qpc, overflow) = firstPacketQPC100ns.addingReportingOverflow(delta)
        precondition(!overflow, "test packet QPC must not overflow")
        let samples = [Float](repeating: -0.25, count: Self.packetFrameCount)
        samples.withUnsafeBufferPointer { buffer in
            ingress.receive(WindowsCapturePacket(
                samples: UnsafePointer(buffer.baseAddress!),
                frameCount: buffer.count,
                channels: channels,
                sampleRate: sampleRate,
                flags: 0,
                devicePosition: UInt64(startFrame),
                qpc100ns: qpc,
                readQPC100ns: qpc,
                packetOffset: 0,
                packetFrames: buffer.count
            ))
        }
    }

    func stopJoin() throws {
        isFenced = true
        ingress = nil
    }
}

@MainActor
private final class WindowsEngineCaptureTestFactory: WindowsCaptureSourceFactory {
    let device: WindowsEngineCaptureTestDevice

    init(device: WindowsEngineCaptureTestDevice) {
        self.device = device
    }

    func open(source _: CaptureSource, device _: WindowsCaptureDeviceSelection) throws -> any WindowsCaptureDevice {
        device
    }

    func devices(source _: CaptureSource) throws -> [WindowsCaptureEndpoint] {
        [WindowsCaptureEndpoint(id: device.endpointID, name: "Engine test endpoint", isDefault: true)]
    }
}

@MainActor
private final class WindowsEngineCaptureDeniedFactory: WindowsCaptureSourceFactory {
    func open(source _: CaptureSource, device _: WindowsCaptureDeviceSelection) throws -> any WindowsCaptureDevice {
        throw WindowsCaptureAdapterError.microphoneAccessDenied
    }

    func devices(source _: CaptureSource) throws -> [WindowsCaptureEndpoint] {
        [WindowsCaptureEndpoint(id: "engine-test-endpoint", name: "Engine test endpoint", isDefault: true)]
    }
}

@MainActor
private final class WindowsEngineCaptureOpenFailureFactory: WindowsCaptureSourceFactory {
    let error: any Error

    init(error: any Error) {
        self.error = error
    }

    func open(source _: CaptureSource, device _: WindowsCaptureDeviceSelection) throws -> any WindowsCaptureDevice {
        throw error
    }

    func devices(source _: CaptureSource) throws -> [WindowsCaptureEndpoint] {
        [WindowsCaptureEndpoint(id: "engine-test-endpoint", name: "Engine test endpoint", isDefault: true)]
    }
}

/// A device that starts but never delivers a packet.
@MainActor
private final class WindowsEngineCaptureSilentDevice: WindowsCaptureDevice {
    let endpointID = "engine-test-endpoint"
    let sampleRate = 16_000.0
    let channels = 1

    func start(ingress _: WindowsCaptureIngress) throws {}
    func stopJoin() throws {}
}

@MainActor
private final class WindowsEngineCaptureSilentFactory: WindowsCaptureSourceFactory {
    func open(source _: CaptureSource, device _: WindowsCaptureDeviceSelection) throws -> any WindowsCaptureDevice {
        WindowsEngineCaptureSilentDevice()
    }

    func devices(source _: CaptureSource) throws -> [WindowsCaptureEndpoint] {
        [WindowsCaptureEndpoint(id: "engine-test-endpoint", name: "Engine test endpoint", isDefault: true)]
    }
}

/// Every reading advances one second, so the first-buffer deadline passes after a few polls.
private final class WindowsEngineCaptureSteppingClock: CaptureClock, @unchecked Sendable {
    private let lock = NSLock()
    private var seconds = 100.0

    func now() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        seconds += 1
        return seconds
    }
}
