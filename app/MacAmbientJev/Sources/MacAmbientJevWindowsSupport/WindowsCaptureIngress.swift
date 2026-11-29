import Foundation
import Synchronization
import MacAmbientJevPipeline

/// A borrowed native packet whose samples are valid during `receive(_:)` only.
public struct WindowsCapturePacket {
    public let samples: UnsafePointer<Float>?
    public let frameCount: Int
    public let channels: Int
    public let sampleRate: Double
    public let flags: UInt32
    public let devicePosition: UInt64
    public let qpc100ns: UInt64
    public let readQPC100ns: UInt64
    public let packetOffset: Int
    public let packetFrames: Int

    public init(
        samples: UnsafePointer<Float>?, frameCount: Int, channels: Int, sampleRate: Double,
        flags: UInt32, devicePosition: UInt64, qpc100ns: UInt64, readQPC100ns: UInt64,
        packetOffset: Int, packetFrames: Int
    ) {
        self.samples = samples
        self.frameCount = frameCount
        self.channels = channels
        self.sampleRate = sampleRate
        self.flags = flags
        self.devicePosition = devicePosition
        self.qpc100ns = qpc100ns
        self.readQPC100ns = readQPC100ns
        self.packetOffset = packetOffset
        self.packetFrames = packetFrames
    }
}

public enum WindowsCaptureIngressFailure: Int32, Sendable, Equatable {
    case none = 0
    case invalidPacket = 1
    case timestamp = 2
    case unknownOutput = 3
    case workerStall = 4
    case activeOutputStall = 5
    case suspended = 6
    case native = 7
}

public enum WindowsCaptureTimestampCheck: Int32, Sendable, Equatable {
    case unspecified = 0
    case nativeTimestampError
    case fragmentStart
    case packetEnd
    case pcmOverlap
    case completedPacketEnd
    case activeIntervalState
    case reconnectWatermark
    case activeTailWatermark
    case activeTailCount
    case reconnectIdleExtent
    case packetQPC
    case qpcRegression
    case deviceReset
    case qpcDelta
    case clockMismatch
    case anchorDevicePosition
    case anchorDelta
    case mappedFrame
    case anchorFrame
    case idleGapOrder
    case idleGapExtent
    case idleGapCount
    case idleAnchorOverlap
    case startupExtent
    case missingGapExtent
}

/// Retained timestamp failure details consumed by `WindowsCaptureSource`.
public struct WindowsCaptureTimestampDetails: Sendable, Equatable {
    public let qpcDeltaFrames: Int64?
    public let deviceDeltaFrames: Int64?
    public let packetFlags: UInt32
    public let idleObserved: Bool
    public let fromHealth: Bool
}

public enum WindowsCaptureGapCheck: Int32, Sendable, Equatable {
    case knownMissing
    case activeTail
    case packetTimeline
    case reconnectIdle
}

public struct WindowsCaptureGapDetails: Sendable, Equatable {
    public let check: WindowsCaptureGapCheck
    public let readLagMilliseconds: Int64?
    public let startFrame: Int64
    public let endFrame: Int64
    public let qpcDeltaFrames: Int64?
    public let deviceDeltaFrames: Int64?
    public let packetFlags: UInt32
    public let idleObserved: Bool
    public let fromHealth: Bool
}

public struct WindowsCapturePacketDiagnosticCounts: Sendable, Equatable {
    public let qpcRegressions: UInt64
    public let preEpochQPCs: UInt64
    public let unrepresentableQPCs: UInt64
    public let nativeTimestampErrors: UInt64
    public let discontinuities: UInt64
    public let deviceOverlaps: UInt64
}

public final class WindowsCaptureIngress: @unchecked Sendable {
    private static let discontinuityFlag: UInt32 = 1
    private static let silentFlag: UInt32 = 2
    private static let timestampErrorFlag: UInt32 = 4
    private static let knownMissingFlag: UInt32 = 8
    private static let maximumCallbackFrames = 512
    private static let maximumPacketFrames = 65_536
    private static let qpcUnitsPerSecond = 10_000_000.0
    private static let healthInterval: TimeInterval = CaptureHealth.stallInterval
    private static let deliveryGraceSeconds = 0.25

    private enum TimeStatus {
        case trusted(frame: Int64)
        case regression(frame: Int64)
        case beforeEpoch
        case unrepresentable
        case nativeTimestampError
    }

    private enum Prefix {
        case none
        case silence(Int64)
        case missing(Int64)

        var frameCount: Int64 {
            switch self {
            case .none: 0
            case .silence(let count), .missing(let count): count
            }
        }
    }

    private struct PacketPlan {
        let timeStatus: TimeStatus
        let prefix: Prefix
    }

    private struct InFlightPacket {
        let position: UInt64
        let qpc: UInt64
        let readQPC: UInt64
        let frameCount: Int
        let flags: UInt32
        let plan: PacketPlan
        let payloadStartFrame: Int64
        var expectedOffset: Int
    }

    private enum DeviceEnd: Equatable {
        case value(UInt64)
        case beyondMaximum
    }

    private enum SignedDeviceGap {
        case positive(UInt64)
        case negative(UInt64?)
        case zero

        var isNegative: Bool {
            if case .negative = self { return true }
            return false
        }

        var int64Value: Int64? {
            switch self {
            case .positive(let magnitude):
                return Int64(exactly: magnitude)
            case .negative(let magnitude):
                guard let magnitude else { return nil }
                if magnitude == UInt64(Int64.max) + 1 { return Int64.min }
                guard let signed = Int64(exactly: magnitude) else { return nil }
                return -signed
            case .zero:
                return 0
            }
        }
    }

    public let sink: TimestampedMonoSink
    public let sampleRate: Double
    public let channels: Int

    private let epochQPC100ns: UInt64
    private let clock: any CaptureClock
    private let loopback: Bool
    private let isInitialCapture: Bool
    private let deliveryGraceFrames: Int64
    private let channelPointers: UnsafeMutablePointer<UnsafePointer<Float>>
    private let strides: UnsafeMutablePointer<Int>
    private var channelPointersInitialized = false

    private let failureCode = Atomic<Int32>(WindowsCaptureIngressFailure.none.rawValue)
    private let nativeError = Atomic<Int32>(0)
    private let heartbeatMillis = Atomic<Int64>(0)
    private let heartbeatSeen = Atomic(false)
    private let firstBufferQPCBits = Atomic<UInt64>(UInt64.max)
    private let firstBufferTimeBits = Atomic<UInt64>(UInt64.max)
    private let qpcRegressionCount = Atomic<UInt64>(0)
    private let preEpochQPCCount = Atomic<UInt64>(0)
    private let unrepresentableQPCCount = Atomic<UInt64>(0)
    private let nativeTimestampErrorCount = Atomic<UInt64>(0)
    private let discontinuityCount = Atomic<UInt64>(0)
    private let deviceOverlapCount = Atomic<UInt64>(0)
    private static let gapDiagnosticCapacity = 64
    private let gapDiagnostics: UnsafeMutablePointer<WindowsCaptureGapDetails?>
    private let gapDiagnosticWrite = Atomic<UInt64>(0)
    private let gapDiagnosticRead = Atomic<UInt64>(0)
    private let droppedGapDiagnosticCount = Atomic<UInt64>(0)

    // All fields below are owned by the serialized receive/health producer.
    private let startedAt: TimeInterval
    private var lastHealthTime: TimeInterval?
    private var previousDeviceEnd: DeviceEnd?
    private var previousQPC100ns: UInt64?
    private var previousHostFrame: Int64?
    private var previousPacketFrames: Int64?
    private var inFlightPacket: InFlightPacket?
    private var producerActivity = false
    private var reconnectStartFrame: Int64?
    private var activeOutput = false
    private var activeWithoutPacketsSince: TimeInterval?
    private var packetSinceHealth = false
    private var idleObservedSincePacket = false
    private var packetQPCDeltaFrames: Int64?
    private var packetDeviceDeltaFrames: Int64?
    private var packetDiagnosticFlags: UInt32 = 0
    private var packetReadLagMilliseconds: Int64?

    private var threeSecondFrameLimit: Int64 {
        Int64((sampleRate * CaptureHealth.stallInterval).rounded(.up))
    }

    public init(
        sink: TimestampedMonoSink, sampleRate: Double, channels: Int,
        epochQPC100ns: UInt64, clock: any CaptureClock, loopback: Bool,
        isInitialCapture: Bool
    ) throws {
        guard sampleRate.isFinite, sampleRate > 0,
              sampleRate.rounded(.towardZero) == sampleRate,
              sampleRate <= Double(UInt32.max) else {
            throw WindowsCaptureAdapterError.invalidConfiguration(
                "Capture sample rate must be a positive integral UInt32 value"
            )
        }
        guard (1...254).contains(channels) else {
            throw WindowsCaptureAdapterError.invalidConfiguration(
                "Capture channel count must be between 1 and 254"
            )
        }
        guard epochQPC100ns > 0 else {
            throw WindowsCaptureAdapterError.invalidConfiguration(
                "Capture QPC epoch must be positive"
            )
        }

        self.sink = sink
        self.sampleRate = sampleRate
        self.channels = channels
        self.epochQPC100ns = epochQPC100ns
        self.clock = clock
        self.loopback = loopback
        self.isInitialCapture = isInitialCapture
        deliveryGraceFrames = Int64((sampleRate * Self.deliveryGraceSeconds).rounded(.up))
        startedAt = clock.now()
        gapDiagnostics = .allocate(capacity: Self.gapDiagnosticCapacity)
        gapDiagnostics.initialize(repeating: nil, count: Self.gapDiagnosticCapacity)
        channelPointers = .allocate(capacity: channels)
        strides = .allocate(capacity: channels)
        strides.initialize(repeating: channels, count: channels)
    }

    deinit {
        gapDiagnostics.deinitialize(count: Self.gapDiagnosticCapacity)
        gapDiagnostics.deallocate()
        if channelPointersInitialized {
            channelPointers.deinitialize(count: channels)
        }
        channelPointers.deallocate()
        strides.deinitialize(count: channels)
        strides.deallocate()
    }

    public var failure: WindowsCaptureIngressFailure? {
        let raw = failureCode.load(ordering: .acquiring)
        guard raw != WindowsCaptureIngressFailure.none.rawValue else { return nil }
        return WindowsCaptureIngressFailure(rawValue: raw)
    }

    // Source retains this property for reporting externally latched timestamp failures.
    public var timestampCheck: WindowsCaptureTimestampCheck { .unspecified }

    public var timestampDetails: WindowsCaptureTimestampDetails {
        WindowsCaptureTimestampDetails(
            qpcDeltaFrames: nil, deviceDeltaFrames: nil, packetFlags: 0,
            idleObserved: false, fromHealth: false
        )
    }

    /// Single control-lane consumer only; also drain after fencing the native producer.
    public func takeGapDiagnostics() -> [WindowsCaptureGapDetails] {
        var result: [WindowsCaptureGapDetails] = []
        var read = gapDiagnosticRead.load(ordering: .relaxed)
        let write = gapDiagnosticWrite.load(ordering: .acquiring)
        while read < write {
            let slot = Int(read % UInt64(Self.gapDiagnosticCapacity))
            result.append(gapDiagnostics[slot]!)
            gapDiagnostics[slot] = nil
            read &+= 1
        }
        gapDiagnosticRead.store(read, ordering: .releasing)
        return result
    }

    /// Control-lane consumer only; atomically drains fixed-size packet anomaly counters.
    public func takePacketDiagnosticCounts() -> WindowsCapturePacketDiagnosticCounts {
        WindowsCapturePacketDiagnosticCounts(
            qpcRegressions: qpcRegressionCount.exchange(0, ordering: .acquiringAndReleasing),
            preEpochQPCs: preEpochQPCCount.exchange(0, ordering: .acquiringAndReleasing),
            unrepresentableQPCs: unrepresentableQPCCount.exchange(0, ordering: .acquiringAndReleasing),
            nativeTimestampErrors: nativeTimestampErrorCount.exchange(0, ordering: .acquiringAndReleasing),
            discontinuities: discontinuityCount.exchange(0, ordering: .acquiringAndReleasing),
            deviceOverlaps: deviceOverlapCount.exchange(0, ordering: .acquiringAndReleasing)
        )
    }

    public func takeDroppedGapDiagnosticCount() -> UInt64 {
        droppedGapDiagnosticCount.exchange(0, ordering: .acquiringAndReleasing)
    }

    private func incrementBounded(_ counter: borrowing Atomic<UInt64>) {
        var current = counter.load(ordering: .relaxed)
        while current < UInt64.max {
            let result = counter.compareExchange(
                expected: current, desired: current + 1, ordering: .relaxed
            )
            if result.exchanged { return }
            current = result.original
        }
    }

    private func recordGap(
        _ check: WindowsCaptureGapCheck, startFrame: Int64, endFrame: Int64,
        fromHealth: Bool = false
    ) {
        guard endFrame > startFrame else { return }
        let write = gapDiagnosticWrite.load(ordering: .relaxed)
        let read = gapDiagnosticRead.load(ordering: .acquiring)
        guard write &- read < UInt64(Self.gapDiagnosticCapacity) else {
            _ = droppedGapDiagnosticCount.add(1, ordering: .relaxed)
            return
        }
        gapDiagnostics[Int(write % UInt64(Self.gapDiagnosticCapacity))] = WindowsCaptureGapDetails(
            check: check, readLagMilliseconds: fromHealth ? nil : packetReadLagMilliseconds,
            startFrame: startFrame, endFrame: endFrame,
            qpcDeltaFrames: fromHealth ? nil : packetQPCDeltaFrames,
            deviceDeltaFrames: fromHealth ? nil : packetDeviceDeltaFrames,
            packetFlags: fromHealth ? 0 : packetDiagnosticFlags,
            idleObserved: idleObservedSincePacket, fromHealth: fromHealth
        )
        gapDiagnosticWrite.store(write &+ 1, ordering: .releasing)
    }

    public var lastHeartbeatMillis: Int64 {
        heartbeatMillis.load(ordering: .acquiring)
    }

    public var nativeErrorCode: Int32 {
        nativeError.load(ordering: .acquiring)
    }

    public var isReady: Bool {
        sink.lastBufferMillis.load(ordering: .acquiring) != 0
    }

    public var firstBufferQPC100ns: UInt64? {
        let qpc = firstBufferQPCBits.load(ordering: .acquiring)
        guard qpc != UInt64.max else { return nil }
        return qpc
    }

    public var firstBufferTime: TimeInterval? {
        let bits = firstBufferTimeBits.load(ordering: .acquiring)
        guard bits != UInt64.max else { return nil }
        return Double(bitPattern: bits)
    }

    public func prepareReconnect(startQPC100ns: UInt64) throws {
        guard loopback else {
            throw WindowsCaptureAdapterError.invalidConfiguration(
                "Reconnect timeline preparation requires loopback capture"
            )
        }
        guard reconnectStartFrame == nil else {
            throw WindowsCaptureAdapterError.invalidConfiguration(
                "Reconnect timeline has already been prepared"
            )
        }
        guard !producerActivity, inFlightPacket == nil,
              previousDeviceEnd == nil,
              sink.lastEndFrame == 0,
              sink.lastBufferMillis.load(ordering: .acquiring) == 0,
              sink.invalidBufferCount.load(ordering: .acquiring) == 0,
              failure == nil else {
            throw WindowsCaptureAdapterError.invalidConfiguration(
                "Reconnect timeline must be prepared before ingress activity"
            )
        }
        let frame: Int64
        if startQPC100ns < epochQPC100ns {
            frame = 0
        } else if let converted = frameForQPC(startQPC100ns) {
            frame = max(0, converted)
        } else {
            throw WindowsCaptureAdapterError.timestamp(
                "Reconnect start QPC does not map to a representable frame"
            )
        }
        reconnectStartFrame = frame
    }

    public func fail(_ failure: WindowsCaptureIngressFailure) {
        guard failure != .none else { return }
        _ = failureCode.compareExchange(
            expected: WindowsCaptureIngressFailure.none.rawValue,
            desired: failure.rawValue,
            ordering: .acquiringAndReleasing
        )
    }

    /// Consumes one native fragment synchronously using fixed callback-path state.
    public func receive(_ packet: WindowsCapturePacket) {
        producerActivity = true
        guard failure == nil else { return }

        packetDiagnosticFlags = packet.flags
        guard packet.flags <= 15,
              packet.frameCount > 0, packet.frameCount <= Self.maximumCallbackFrames,
              packet.channels == channels, packet.sampleRate == sampleRate,
              packet.packetFrames >= 1, packet.packetFrames <= Self.maximumPacketFrames,
              packet.packetOffset >= 0,
              packet.packetOffset <= packet.packetFrames,
              packet.frameCount <= packet.packetFrames - packet.packetOffset else {
            fail(.invalidPacket)
            return
        }
        if packet.flags & Self.silentFlag != 0,
           packet.flags & Self.knownMissingFlag != 0 {
            fail(.invalidPacket)
            return
        }

        let isNewPacket = packet.packetOffset == 0
        var packetState: InFlightPacket?
        if isNewPacket {
            guard inFlightPacket == nil else { fail(.invalidPacket); return }
        } else {
            guard let current = inFlightPacket,
                  packet.devicePosition == current.position,
                  packet.qpc100ns == current.qpc,
                  packet.readQPC100ns == current.readQPC,
                  packet.packetFrames == current.frameCount,
                  packet.flags == current.flags,
                  packet.packetOffset == current.expectedOffset else {
                fail(.invalidPacket)
                return
            }
            packetState = current
        }

        let isSilent = packet.flags & Self.silentFlag != 0
        let isKnownMissing = packet.flags & Self.knownMissingFlag != 0
        if !isSilent && !isKnownMissing {
            guard let samples = packet.samples else {
                fail(.invalidPacket)
                return
            }
            for index in 0..<(packet.frameCount * channels) where !samples[index].isFinite {
                fail(.invalidPacket)
                return
            }
        }

        packetReadLagMilliseconds = Self.readLagMilliseconds(
            readQPC100ns: packet.readQPC100ns, packetQPC100ns: packet.qpc100ns,
            flags: packet.flags
        )
        if isNewPacket {
            guard let plan = makePacketPlan(packet) else { return }
            guard apply(plan.prefix) else { return }
            packetState = InFlightPacket(
                position: packet.devicePosition, qpc: packet.qpc100ns,
                readQPC: packet.readQPC100ns, frameCount: packet.packetFrames,
                flags: packet.flags, plan: plan, payloadStartFrame: sink.lastEndFrame,
                expectedOffset: 0
            )
            if reconnectStartFrame != nil { reconnectStartFrame = nil }
        }
        guard var current = packetState else {
            fail(.invalidPacket)
            return
        }

        guard canAppend(packet.frameCount) else {
            fail(.invalidPacket)
            return
        }
        if isSilent {
            guard ensureReadinessDeadline() else { return }
            sink.appendSilence(frameCount: packet.frameCount)
        } else if isKnownMissing {
            sink.appendInvalidBuffer(frameCount: packet.frameCount)
        } else {
            guard ensureReadinessDeadline() else { return }
            let samples = packet.samples!
            for channel in 0..<channels {
                let channelPointer = samples.advanced(by: channel)
                if channelPointersInitialized {
                    channelPointers[channel] = channelPointer
                } else {
                    channelPointers.advanced(by: channel).initialize(to: channelPointer)
                }
            }
            channelPointersInitialized = true
            sink.receive(
                channels: UnsafePointer(channelPointers), strides: UnsafePointer(strides),
                channelCount: channels, frameCount: packet.frameCount, startFrame: sink.lastEndFrame
            )
        }

        current.expectedOffset += packet.frameCount
        if current.expectedOffset == packet.packetFrames {
            completePacket(state: current, isKnownMissing: isKnownMissing)
        } else {
            inFlightPacket = current
        }
        let readinessQPC: UInt64
        if case .nativeTimestampError = current.plan.timeStatus {
            readinessQPC = packet.readQPC100ns
        } else {
            readinessQPC = packet.qpc100ns
        }
        recordReadiness(qpc100ns: readinessQPC)
    }

    private func makePacketPlan(_ packet: WindowsCapturePacket) -> PacketPlan? {
        let timeStatus = classifyTime(packet)
        packetQPCDeltaFrames = nil
        packetDeviceDeltaFrames = nil
        if let frame = diagnosticFrame(timeStatus), let previousHostFrame {
            let (delta, overflow) = frame.subtractingReportingOverflow(previousHostFrame)
            if !overflow { packetQPCDeltaFrames = delta }
        }
        let deviceGap = previousDeviceEnd.map {
            Self.deviceGap(position: packet.devicePosition, previousEnd: $0)
        }
        packetDeviceDeltaFrames = deviceGap?.int64Value
        if deviceGap?.isNegative == true { incrementBounded(deviceOverlapCount) }

        switch timeStatus {
        case .trusted(_):
            break
        case .regression(_):
            incrementBounded(qpcRegressionCount)
        case .beforeEpoch:
            incrementBounded(preEpochQPCCount)
        case .unrepresentable:
            incrementBounded(unrepresentableQPCCount)
        case .nativeTimestampError:
            incrementBounded(nativeTimestampErrorCount)
        }
        if packet.flags & Self.discontinuityFlag != 0 {
            incrementBounded(discontinuityCount)
        }

        let tail = sink.lastEndFrame
        guard tail >= 0 else {
            fail(.invalidPacket)
            return nil
        }
        let hostFrame = trustedFrame(timeStatus)
        let loopbackIdle = loopback && (
            idleObservedSincePacket || (previousDeviceEnd == nil && isReady)
        )

        let prefix: Prefix
        if reconnectStartFrame != nil {
            if let hostFrame {
                prefix = .missing(max(0, hostFrame - tail))
            } else {
                prefix = .none
            }
        } else if loopbackIdle, let hostFrame {
            let count = max(0, hostFrame - tail)
            guard count < threeSecondFrameLimit else {
                fail(.suspended)
                return nil
            }
            prefix = .silence(count)
        } else if isInitialCapture, previousDeviceEnd == nil, tail == 0,
                  let hostFrame {
            let count = max(0, hostFrame - tail)
            prefix = packet.flags & Self.knownMissingFlag != 0
                ? .missing(count)
                : .silence(count)
        } else if !isInitialCapture, previousDeviceEnd == nil, tail == 0,
                  let hostFrame {
            prefix = .missing(max(0, hostFrame - tail))
        } else if let deviceGap, !idleObservedSincePacket {
            prefix = activePrefix(timeStatus: timeStatus, deviceGap: deviceGap)
        } else {
            prefix = .none
        }

        if prefix.frameCount > 0, isInitialCapture, previousDeviceEnd == nil,
           reconnectStartFrame == nil, tail == 0,
           Double(prefix.frameCount) >= sampleRate * CaptureHealth.firstBufferDeadline {
            fail(.workerStall)
            return nil
        }
        guard failure == nil else { return nil }
        return PacketPlan(timeStatus: timeStatus, prefix: prefix)
    }

    private func activePrefix(
        timeStatus: TimeStatus, deviceGap: SignedDeviceGap
    ) -> Prefix {
        let hostFrame = trustedFrame(timeStatus)

        if case .nativeTimestampError = timeStatus {
            guard case .positive(let magnitude) = deviceGap else { return .none }
            return activeMissing(magnitude)
        }
        guard let hostFrame, let previousHostFrame, let previousPacketFrames else {
            return .none
        }
        let (hostDelta, hostDeltaOverflow) = hostFrame.subtractingReportingOverflow(previousHostFrame)
        guard !hostDeltaOverflow else { return .none }
        let (qpcExcess, excessOverflow) = hostDelta.subtractingReportingOverflow(previousPacketFrames)
        let excess = excessOverflow ? Int64.min : qpcExcess
        let period = previousPacketFrames
        if case .positive(let magnitude) = deviceGap,
           Self.distanceLessThan(magnitude, excess, period) {
            return activeMissing(magnitude)
        }
        if excess >= period {
            return activeMissing(UInt64(excess))
        }
        return .none
    }

    private func activeMissing(_ frameCount: UInt64) -> Prefix {
        guard frameCount < UInt64(threeSecondFrameLimit) else {
            fail(.activeOutputStall)
            return .none
        }
        return .missing(Int64(frameCount))
    }

    private func classifyTime(_ packet: WindowsCapturePacket) -> TimeStatus {
        if packet.flags & Self.timestampErrorFlag != 0 || packet.qpc100ns == 0 {
            return .nativeTimestampError
        }
        guard packet.qpc100ns >= epochQPC100ns else { return .beforeEpoch }
        guard let frame = frameForQPC(packet.qpc100ns) else { return .unrepresentable }
        if let previousQPC100ns, packet.qpc100ns < previousQPC100ns {
            return .regression(frame: frame)
        }
        return .trusted(frame: frame)
    }

    private func trustedFrame(_ status: TimeStatus) -> Int64? {
        if case .trusted(let frame) = status { return frame }
        return nil
    }

    private func diagnosticFrame(_ status: TimeStatus) -> Int64? {
        switch status {
        case .trusted(let frame), .regression(let frame): return frame
        case .beforeEpoch, .unrepresentable, .nativeTimestampError: return nil
        }
    }

    private static func deviceGap(position: UInt64, previousEnd: DeviceEnd) -> SignedDeviceGap {
        switch previousEnd {
        case .value(let end):
            if position > end { return .positive(position - end) }
            if position < end { return .negative(end - position) }
            return .zero
        case .beyondMaximum:
            return .negative(nil)
        }
    }

    private func apply(_ prefix: Prefix) -> Bool {
        let count64 = prefix.frameCount
        guard count64 >= 0, let count = Int(exactly: count64), canAppend(count) else {
            fail(.invalidPacket)
            return false
        }
        guard count > 0 else { return true }
        let start = sink.lastEndFrame
        let end = start + count64
        switch prefix {
        case .none:
            return true
        case .silence(_):
            guard ensureReadinessDeadline() else { return false }
            sink.appendSilence(frameCount: count)
        case .missing(_):
            recordGap(.packetTimeline, startFrame: start, endFrame: end)
            sink.appendMissingCallback(frameCount: count)
        }
        return true
    }

    private func completePacket(state: InFlightPacket, isKnownMissing: Bool) {
        let (deviceEndValue, deviceEndOverflow) = state.position.addingReportingOverflow(
            UInt64(state.frameCount)
        )
        let deviceEnd: DeviceEnd = deviceEndOverflow
            ? .beyondMaximum : .value(deviceEndValue)
        let priorHostFrame = previousHostFrame
        let priorPacketFrames = previousPacketFrames

        switch state.plan.timeStatus {
        case .trusted(let frame), .regression(let frame):
            previousHostFrame = frame
            previousQPC100ns = state.qpc
        case .beforeEpoch, .unrepresentable:
            previousHostFrame = nil
            previousQPC100ns = nil
        case .nativeTimestampError:
            if let priorHostFrame, let priorPacketFrames {
                let (advance, advanceOverflow) = priorPacketFrames.addingReportingOverflow(
                    state.plan.prefix.frameCount
                )
                let (predicted, hostOverflow) = priorHostFrame.addingReportingOverflow(advance)
                previousHostFrame = advanceOverflow || hostOverflow ? nil : predicted
            } else {
                previousHostFrame = nil
            }
        }

        previousDeviceEnd = deviceEnd
        previousPacketFrames = Int64(state.frameCount)
        if isKnownMissing {
            recordGap(.knownMissing, startFrame: state.payloadStartFrame, endFrame: sink.lastEndFrame)
        }
        idleObservedSincePacket = false
        inFlightPacket = nil
        if !isKnownMissing { packetSinceHealth = true }
    }

    public func health(watermarkQPC100ns: UInt64, outputState: Int32, error: Int32) {
        producerActivity = true
        guard failure == nil else { return }
        guard error == 0 else {
            nativeError.store(error, ordering: .releasing)
            fail(.native)
            return
        }
        guard outputState == 0 || outputState == 1 else {
            fail(.unknownOutput)
            return
        }
        guard inFlightPacket == nil else {
            fail(.invalidPacket)
            return
        }

        let now = clock.now()
        guard now.isFinite, now >= startedAt,
              let nowMillis = Self.milliseconds(now) else {
            fail(.suspended)
            return
        }
        if let lastHealthTime {
            let elapsed = now - lastHealthTime
            guard elapsed >= 0, elapsed < Self.healthInterval else {
                fail(.suspended)
                return
            }
        }
        lastHealthTime = now
        heartbeatMillis.store(nowMillis, ordering: .releasing)
        heartbeatSeen.store(true, ordering: .releasing)
        let hadPacket = packetSinceHealth
        packetSinceHealth = false
        guard loopback else { return }

        if outputState == 0 { idleObservedSincePacket = true }
        if outputState == 1 {
            if !activeOutput || hadPacket || activeWithoutPacketsSince == nil {
                activeWithoutPacketsSince = now
            }
            activeOutput = true
        } else if activeOutput, hadPacket {
            activeWithoutPacketsSince = now
        }
        if activeOutput {
            guard let activeWithoutPacketsSince else {
                fail(.activeOutputStall)
                return
            }
            let duration = now - activeWithoutPacketsSince
            guard duration >= 0 else {
                fail(.suspended)
                return
            }
            guard duration < CaptureHealth.stallInterval else {
                fail(.activeOutputStall)
                return
            }
        }
        if outputState == 1 { return }
        guard let settledFrame = settledFrame(forWatermark: watermarkQPC100ns) else {
            return
        }
        if activeOutput {
            if let reconnectStartFrame {
                self.reconnectStartFrame = max(reconnectStartFrame, settledFrame)
                activeOutput = false
                self.activeWithoutPacketsSince = nil
                return
            }
            let endFrame = sink.lastEndFrame
            if settledFrame > endFrame {
                let missing = settledFrame - endFrame
                guard let count = Int(exactly: missing), canAppend(count) else {
                    fail(.invalidPacket)
                    return
                }
                recordGap(.activeTail, startFrame: endFrame, endFrame: settledFrame, fromHealth: true)
                sink.appendInvalidBuffer(frameCount: count)
            }
            activeOutput = false
            self.activeWithoutPacketsSince = nil
            return
        }

        if let reconnectStartFrame {
            guard settledFrame > reconnectStartFrame else { return }
            let endFrame = sink.lastEndFrame
            let missing = max(0, reconnectStartFrame - endFrame)
            guard let count = Int(exactly: missing), canAppend(count) else {
                fail(.invalidPacket)
                return
            }
            if count > 0 {
                recordGap(
                    .reconnectIdle, startFrame: endFrame, endFrame: endFrame + missing,
                    fromHealth: true
                )
                sink.appendMissingCallback(frameCount: count)
            }
            self.reconnectStartFrame = nil
        }

        let endFrame = sink.lastEndFrame
        guard settledFrame > endFrame else { return }
        let uncoveredFrames = settledFrame - endFrame
        guard uncoveredFrames < threeSecondFrameLimit else {
            fail(.suspended)
            return
        }
        let halfSecondFrames = Int((sampleRate * 0.5).rounded(.down))
        guard halfSecondFrames > 0 else { return }
        let count = Int(min(uncoveredFrames, Int64(halfSecondFrames)))
        guard canAppend(count), ensureReadinessDeadline() else {
            if failure == nil { fail(.invalidPacket) }
            return
        }
        sink.appendSilence(frameCount: count)
        recordReadiness(qpc100ns: watermarkQPC100ns)
    }

    /// The health-fill boundary at the watermark, excluding delivery grace.
    private func settledFrame(forWatermark watermark: UInt64) -> Int64? {
        guard watermark >= epochQPC100ns, let frame = frameForQPC(watermark) else { return nil }
        return max(0, frame - deliveryGraceFrames)
    }

    /// Consumer-side liveness check. `now` is supplied explicitly for deterministic tests.
    @discardableResult
    public func poll(now: TimeInterval) -> WindowsCaptureIngressFailure? {
        if let failure { return failure }
        guard now.isFinite, now >= 0 else {
            fail(.suspended)
            return failure
        }
        if now < startedAt {
            fail(.suspended)
            return failure
        }
        if !isReady, now - startedAt >= CaptureHealth.firstBufferDeadline {
            fail(.workerStall)
            return failure
        }
        if heartbeatSeen.load(ordering: .acquiring) {
            let last = heartbeatMillis.load(ordering: .acquiring)
            let lastSeconds = Double(last) / 1_000
            if now >= lastSeconds,
               now - lastSeconds >= CaptureHealth.stallInterval {
                fail(.workerStall)
                return failure
            }
        }
        if !loopback,
           CaptureHealth.hasStalled(
               startedAt: startedAt,
               lastBufferMillis: sink.lastBufferMillis.load(ordering: .acquiring),
               now: now
           ) {
            fail(.workerStall)
        }
        return failure
    }

    private func ensureReadinessDeadline() -> Bool {
        guard !isReady else { return true }
        let now = clock.now()
        guard now.isFinite, now >= startedAt else {
            fail(.suspended)
            return false
        }
        guard now - startedAt < CaptureHealth.firstBufferDeadline else {
            fail(.workerStall)
            return false
        }
        return true
    }

    private func canAppend(_ frameCount: Int) -> Bool {
        guard frameCount >= 0, let count = Int64(exactly: frameCount) else { return false }
        let tail = sink.lastEndFrame
        guard tail >= 0 else { return false }
        let (end, overflow) = tail.addingReportingOverflow(count)
        return !overflow && end >= tail
    }

    private static func distanceLessThan(_ lhs: UInt64, _ rhs: Int64, _ limit: Int64) -> Bool {
        guard limit > 0 else { return false }
        let distance: UInt64
        if rhs >= 0 {
            let rhsMagnitude = UInt64(rhs)
            distance = lhs >= rhsMagnitude ? lhs - rhsMagnitude : rhsMagnitude - lhs
        } else {
            let (sum, overflow) = lhs.addingReportingOverflow(rhs.magnitude)
            guard !overflow else { return false }
            distance = sum
        }
        return distance < UInt64(limit)
    }

    private static func readLagMilliseconds(
        readQPC100ns: UInt64, packetQPC100ns: UInt64, flags: UInt32
    ) -> Int64? {
        guard flags & Self.timestampErrorFlag == 0, packetQPC100ns != 0 else { return nil }
        if readQPC100ns >= packetQPC100ns {
            return Int64((readQPC100ns - packetQPC100ns) / 10_000)
        }
        return -Int64((packetQPC100ns - readQPC100ns) / 10_000)
    }

    private func frameForQPC(_ qpc: UInt64) -> Int64? {
        guard qpc >= epochQPC100ns else { return nil }
        let elapsed = Double(qpc - epochQPC100ns) / Self.qpcUnitsPerSecond
        let rawFrames = elapsed * sampleRate
        guard rawFrames.isFinite, rawFrames >= 0, rawFrames < Double(Int64.max) else { return nil }
        let rounded = rawFrames.rounded()
        guard rounded >= 0, rounded < Double(Int64.max) else { return nil }
        return Int64(rounded)
    }

    private func recordReadiness(qpc100ns: UInt64) {
        guard sink.lastBufferMillis.load(ordering: .acquiring) != 0,
              failure == nil else { return }
        let now = clock.now()
        guard now.isFinite, now >= 0 else { return }
        _ = firstBufferQPCBits.compareExchange(
            expected: UInt64.max,
            desired: qpc100ns,
            ordering: .acquiringAndReleasing
        )
        _ = firstBufferTimeBits.compareExchange(
            expected: UInt64.max,
            desired: now.bitPattern,
            ordering: .acquiringAndReleasing
        )
    }

    private static func milliseconds(_ time: TimeInterval) -> Int64? {
        let value = time * 1_000
        guard value.isFinite, value >= 0, value < Double(Int64.max) else { return nil }
        let rounded = value.rounded(.towardZero)
        guard rounded < Double(Int64.max) else { return nil }
        return Int64(rounded)
    }
}
