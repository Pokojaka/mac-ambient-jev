import Foundation
import Synchronization
import Testing
@testable import MacAmbientJevWindowsSupport
import MacAmbientJevCore
import MacAmbientJevPipeline

private final class IngressTestClock: CaptureClock, @unchecked Sendable {
    private let millis: Atomic<Int64>

    init(millis: Int64 = 10_000) {
        self.millis = Atomic(millis)
    }

    func now() -> TimeInterval {
        Double(millis.load(ordering: .acquiring)) / 1_000
    }

    func setMillis(_ value: Int64) {
        millis.store(value, ordering: .releasing)
    }
}

private struct IngressHarness {
    let ingress: WindowsCaptureIngress
    let sink: TimestampedMonoSink
    let ring: AudioBlockRing
    let clock: IngressTestClock
}

private func makeIngress(
    sampleRate: Double = 48_000,
    channels: Int = 1,
    loopback: Bool = false,
    isInitialCapture: Bool = true,
    epoch: UInt64 = 10_000_000,
    startMillis: Int64 = 10_000,
    ringCapacity: Int = 64,
    blockFrameCapacity: Int = 512,
    sinkFrameCapacity: Int = 512
) throws -> IngressHarness {
    let clock = IngressTestClock(millis: startMillis)
    let ring = AudioBlockRing(
        capacity: ringCapacity, blockFrameCapacity: blockFrameCapacity,
        sampleRate: sampleRate
    )
    let sink = TimestampedMonoSink(
        ring: ring, frameCapacity: sinkFrameCapacity, clock: clock, meter: nil
    )
    let ingress = try WindowsCaptureIngress(
        sink: sink, sampleRate: sampleRate, channels: channels,
        epochQPC100ns: epoch, clock: clock, loopback: loopback,
        isInitialCapture: isInitialCapture
    )
    return IngressHarness(ingress: ingress, sink: sink, ring: ring, clock: clock)
}

private func qpc(_ frame: Int, sampleRate: Double = 48_000, epoch: UInt64 = 10_000_000) -> UInt64 {
    epoch + UInt64((Double(frame) * 10_000_000 / sampleRate).rounded())
}

private func receive(
    _ ingress: WindowsCaptureIngress,
    samples: [Float]?,
    frameCount: Int,
    channels: Int = 1,
    sampleRate: Double = 48_000,
    flags: UInt32 = 0,
    devicePosition: UInt64 = 0,
    qpc100ns: UInt64 = 10_000_000,
    readQPC100ns: UInt64? = nil,
    packetOffset: Int = 0,
    packetFrames: Int? = nil
) {
    let packet = WindowsCapturePacket(
        samples: nil, frameCount: frameCount, channels: channels,
        sampleRate: sampleRate, flags: flags, devicePosition: devicePosition,
        qpc100ns: qpc100ns, readQPC100ns: readQPC100ns ?? qpc100ns,
        packetOffset: packetOffset, packetFrames: packetFrames ?? frameCount
    )
    guard let samples else {
        ingress.receive(packet)
        return
    }
    samples.withUnsafeBufferPointer { buffer in
        let packetWithSamples = WindowsCapturePacket(
            samples: UnsafePointer(buffer.baseAddress!), frameCount: frameCount,
            channels: channels, sampleRate: sampleRate, flags: flags,
            devicePosition: devicePosition, qpc100ns: qpc100ns,
            readQPC100ns: readQPC100ns ?? qpc100ns,
            packetOffset: packetOffset, packetFrames: packetFrames ?? frameCount
        )
        ingress.receive(packetWithSamples)
    }
}

private func drain(_ ring: AudioBlockRing) -> [AudioBlock] {
    var result: [AudioBlock] = []
    while let block = ring.pop() { result.append(block) }
    return result
}

private func makeDurableIngressDrain(
    ring: AudioBlockRing, sampleRate: Double = 16_000
) throws -> (directory: URL, drain: AudioCaptureDrain) {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "WindowsCaptureIngress-\(UUID().uuidString)", directoryHint: .isDirectory)
    let writer = try DurableAudioWriter(
        directory: directory, chunkDurationSeconds: 1, sessionURL: directory
    )
    let captureDrain = AudioCaptureDrain(
        ring: ring, writer: writer, converter: try CanonicalAudioResampler(sampleRate: sampleRate)
    )
    return (directory, captureDrain)
}

struct WindowsCaptureIngressTests {
    @Test(arguments: [Int64(123_456), Int64(-20_001)])
    func testOneFrameLossRetainsPCMAndSignedReadLag(readLag100ns: Int64) throws {
        let harness = try makeIngress(loopback: true)
        receive(harness.ingress, samples: [0.25], frameCount: 1)
        let packetQPC = qpc(2)
        receive(
            harness.ingress, samples: [0.75], frameCount: 1, devicePosition: 2,
            qpc100ns: packetQPC,
            readQPC100ns: UInt64(Int64(packetQPC) + readLag100ns)
        )

        #expect(harness.ingress.failure == nil)
        let blocks = drain(harness.ring)
        #expect(blocks.flatMap(\.samples) == [0.25, 0.75])
        #expect(blocks.compactMap(\.gap) == [
            AudioGap(startFrame: 1, frameCount: 1, reason: .missingCallback)
        ])
        let evidence = harness.ingress.takeGapDiagnostics()
        #expect(evidence.count == 1)
        #expect(evidence.first?.startFrame == 1)
        #expect(evidence.first?.endFrame == 2)
        #expect(evidence.first?.readLagMilliseconds == (readLag100ns / 10_000))
        let details = try #require(evidence.first)
        let message = WindowsCaptureSource.describeGapDiagnostic(details, sampleRate: 48_000)
        #expect(message.contains("frameCount: 1"))
        #expect(message.contains("readLagMs:"))
        #expect(!message.contains("\n"))
    }

    @Test func testFragmentReadQPCMustMatchFirstFragment() throws {
        let harness = try makeIngress()
        receive(
            harness.ingress, samples: [0.25], frameCount: 1,
            readQPC100ns: 10_100_000, packetFrames: 2
        )
        receive(
            harness.ingress, samples: [0.75], frameCount: 1,
            readQPC100ns: 10_100_001, packetOffset: 1, packetFrames: 2
        )
        #expect(harness.ingress.failure == .invalidPacket)
        #expect(harness.sink.lastEndFrame == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func testStartupSilenceAndLaterMissingCallbackAreDurable(
        loopback: Bool, laterGap: Bool
    ) async throws {
        let harness = try makeIngress(sampleRate: 16_000, loopback: loopback)
        let durable = try makeDurableIngressDrain(ring: harness.ring)
        defer { try? FileManager.default.removeItem(at: durable.directory) }
        harness.clock.setMillis(10_125)
        receive(
            harness.ingress, samples: [0.25, 0.5], frameCount: 2,
            sampleRate: 16_000, devicePosition: 42_000, qpc100ns: 11_250_000
        )
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 2_002)
        #expect(harness.ring.dropoutCount == 0)
        #expect(harness.ingress.firstBufferQPC100ns == 11_250_000)
        if laterGap {
            receive(
                harness.ingress, samples: [-0.25, -0.5], frameCount: 2,
                sampleRate: 16_000, devicePosition: 42_400, qpc100ns: 11_500_000
            )
        }
        let endFrame: Int64 = laterGap ? 2_402 : 2_002
        let checkpoint = try await durable.drain.finish()
        #expect(checkpoint.committedFrames == endFrame)
        #expect(checkpoint.gapEvents == (laterGap ? [
            AudioGapEvent(startFrame: 2_002, frameCount: 398, reason: .missingCallback)
        ] : []))
        let samples = try ProcessingTimelineReader(
            directory: durable.directory, checkpoint: checkpoint, sessionURL: durable.directory
        ).readSamples(frameRange: 0..<endFrame)
        #expect(samples[..<2_000].allSatisfy { $0 == 0 })
        #expect(Array(samples[2_000..<2_002]) == [0.25, 0.5])
        if laterGap {
            #expect(samples[2_002..<2_400].allSatisfy { $0 == 0 })
            #expect(Array(samples[2_400...]) == [-0.25, -0.5])
        }
    }

    @Test func testMicrophoneReconnectLeadingSpanRemainsMissing() async throws {
        let harness = try makeIngress(sampleRate: 16_000, isInitialCapture: false)
        let durable = try makeDurableIngressDrain(ring: harness.ring)
        defer { try? FileManager.default.removeItem(at: durable.directory) }
        receive(
            harness.ingress, samples: [0.25, 0.5], frameCount: 2,
            sampleRate: 16_000, qpc100ns: 11_250_000
        )
        let checkpoint = try await durable.drain.finish()
        #expect(harness.ingress.failure == nil)
        #expect(checkpoint.committedFrames == 2_002)
        #expect(checkpoint.gapEvents == [
            AudioGapEvent(startFrame: 0, frameCount: 2_000, reason: .missingCallback)
        ])
    }

    @Test func testStartupReadinessDeadlineRejectsPaddingAndElapsedTime() throws {
        let elapsed = try makeIngress(sampleRate: 16_000)
        elapsed.clock.setMillis(13_000)
        receive(elapsed.ingress, samples: [0.25], frameCount: 1, sampleRate: 16_000)
        #expect(elapsed.ingress.failure == .workerStall)
        #expect(elapsed.sink.lastEndFrame == 0)
        #expect(!elapsed.ingress.isReady)
        #expect(drain(elapsed.ring).isEmpty)

        let padding = try makeIngress(sampleRate: 16_000)
        receive(
            padding.ingress, samples: [0.25], frameCount: 1, sampleRate: 16_000,
            qpc100ns: qpc(48_000, sampleRate: 16_000)
        )
        #expect(padding.ingress.failure == .workerStall)
        #expect(padding.sink.lastEndFrame == 0)
        #expect(!padding.ingress.isReady)
        #expect(drain(padding.ring).isEmpty)
    }

    @Test func testKnownMissingFirstPacketCannotBecomeReadyFromLeadingExtent() throws {
        let harness = try makeIngress(sampleRate: 16_000)
        receive(
            harness.ingress, samples: nil, frameCount: 2, sampleRate: 16_000,
            flags: 8, qpc100ns: 11_250_000
        )
        #expect(harness.ingress.failure == nil)
        #expect(!harness.ingress.isReady)
        #expect(harness.ingress.firstBufferQPC100ns == nil)
        #expect(harness.sink.lastEndFrame == 2_002)
        let blocks = drain(harness.ring)
        #expect(blocks.compactMap(\.gap) == [
            AudioGap(startFrame: 0, frameCount: 2_000, reason: .missingCallback),
            AudioGap(startFrame: 2_000, frameCount: 2, reason: .invalidBuffer)
        ])
        #expect(blocks.allSatisfy { $0.samples.isEmpty })
    }

    @Test func testFirstBufferQPCIsLatchedOnceFromFirstValidPacket() throws {
        let harness = try makeIngress()
        receive(harness.ingress, samples: [0.25], frameCount: 1, qpc100ns: 10_000_000)
        #expect(harness.ingress.firstBufferQPC100ns == 10_000_000)
        #expect(harness.ingress.firstBufferTime == 10)
        harness.clock.setMillis(11_000)
        receive(
            harness.ingress, samples: [0.5], frameCount: 1,
            devicePosition: 1, qpc100ns: 10_000_208
        )
        #expect(harness.ingress.firstBufferQPC100ns == 10_000_000)
        #expect(harness.ingress.firstBufferTime == 10)
    }

    @Test func testInvalidPacketDoesNotLatchFirstBufferQPC() throws {
        let harness = try makeIngress()
        receive(harness.ingress, samples: [0.25], frameCount: 1, flags: 16)
        #expect(harness.ingress.failure == .invalidPacket)
        #expect(harness.ingress.firstBufferQPC100ns == nil)
        #expect(harness.ingress.firstBufferTime == nil)
    }

    @Test func testIdleLoopbackWatermarkCreatesAtMostHalfSecondSilence() throws {
        let harness = try makeIngress(loopback: true)
        harness.ingress.health(watermarkQPC100ns: 20_000_000, outputState: 0, error: 0)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 24_000)
        let blocks = drain(harness.ring)
        #expect(blocks.reduce(0) { $0 + $1.samples.count } == 24_000)
        #expect(blocks.flatMap(\.samples).allSatisfy { $0 == 0 })
        #expect(harness.ingress.isReady)
        #expect(harness.ingress.firstBufferQPC100ns == 20_000_000)
    }

    @Test func testMicrophoneHealthNeverSynthesizesIdleSilence() throws {
        let harness = try makeIngress(loopback: false)
        harness.ingress.health(watermarkQPC100ns: 20_000_000, outputState: 0, error: 0)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 0)
        #expect(!harness.ingress.isReady)
    }

    @Test func testReconnectPreparationBeforeEpochClampsToZeroAndDefersWrites() throws {
        let harness = try makeIngress(loopback: true)
        try harness.ingress.prepareReconnect(startQPC100ns: 9_999_999)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 0)
        #expect(harness.ring.dropoutCount == 0)
        #expect(drain(harness.ring).isEmpty)
        #expect(!harness.ingress.isReady)

        receive(
            harness.ingress, samples: [0.25, -0.5], frameCount: 2,
            qpc100ns: 9_999_999
        )
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 2)
        #expect(harness.ring.dropoutCount == 0)
        #expect(drain(harness.ring).flatMap(\.samples) == [0.25, -0.5])
    }

    @Test func testPreparedReconnectWritesOneMissingPrefixAtFirstPacket() throws {
        let harness = try makeIngress(
            sampleRate: 16_000, loopback: true,
            epoch: 1_000_000_000, startMillis: 105_000
        )
        try harness.ingress.prepareReconnect(startQPC100ns: 1_050_000_000)
        #expect(harness.sink.lastEndFrame == 0)
        #expect(harness.ring.dropoutCount == 0)
        #expect(drain(harness.ring).isEmpty)
        #expect(!harness.ingress.isReady)

        receive(
            harness.ingress, samples: [0.25, -0.5], frameCount: 2,
            sampleRate: 16_000, qpc100ns: 1_051_250_000
        )
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(blocks.compactMap(\.gap) == [
            AudioGap(startFrame: 0, frameCount: 82_000, reason: .missingCallback)
        ])
        #expect(blocks.flatMap(\.samples) == [0.25, -0.5])
        #expect(harness.ring.dropoutCount == 1)
        #expect(harness.sink.lastEndFrame == 82_002)
        #expect(harness.ingress.firstBufferQPC100ns == 1_051_250_000)
        #expect(harness.ingress.isReady)
    }

    @Test func testFirstPacketAfterFreshIdleHealthFillsDeliveryGraceWithoutGap() async throws {
        let harness = try makeIngress(
            sampleRate: 16_000, channels: 1, loopback: true, epoch: 10_000_000,
            ringCapacity: 64
        )
        let durable = try makeDurableIngressDrain(ring: harness.ring)
        defer { try? FileManager.default.removeItem(at: durable.directory) }

        harness.ingress.health(watermarkQPC100ns: 15_000_000, outputState: 0, error: 0)
        receive(
            harness.ingress, samples: [0.25, -0.5], frameCount: 2,
            sampleRate: 16_000, qpc100ns: 15_000_000
        )

        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 8_002)
        #expect(harness.ring.dropoutCount == 0)
        let checkpoint = try await durable.drain.finish()
        #expect(checkpoint.committedFrames == 8_002)
        #expect(checkpoint.gapEvents.isEmpty)
        #expect(harness.ring.dropoutCount == 0)
        let samples = try ProcessingTimelineReader(
            directory: durable.directory, checkpoint: checkpoint, sessionURL: durable.directory
        ).readSamples(frameRange: 0..<8_002)
        #expect(samples.count == 8_002)
        #expect(samples[..<8_000].allSatisfy { $0 == 0 })
        #expect(Array(samples[8_000...]) == [0.25, -0.5])
    }

    @Test func testFirstPacketAfterPreparedReconnectHealthFillsDeliveryGrace() async throws {
        let harness = try makeIngress(
            sampleRate: 16_000, channels: 1, loopback: true, epoch: 10_000_000,
            ringCapacity: 64
        )
        let durable = try makeDurableIngressDrain(ring: harness.ring)
        defer { try? FileManager.default.removeItem(at: durable.directory) }
        try harness.ingress.prepareReconnect(startQPC100ns: 60_000_000)

        harness.ingress.health(watermarkQPC100ns: 65_000_000, outputState: 0, error: 0)
        #expect(harness.sink.lastEndFrame == 84_000)
        receive(
            harness.ingress, samples: [0.25, -0.5], frameCount: 2,
            sampleRate: 16_000, qpc100ns: 65_000_000
        )

        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 88_002)
        #expect(harness.ring.dropoutCount == 1)
        let checkpoint = try await durable.drain.finish()
        #expect(checkpoint.committedFrames == 88_002)
        #expect(checkpoint.gapEvents == [
            AudioGapEvent(startFrame: 0, frameCount: 80_000, reason: .missingCallback)
        ])
        #expect(harness.ring.dropoutCount == 1)
        let samples = try ProcessingTimelineReader(
            directory: durable.directory, checkpoint: checkpoint, sessionURL: durable.directory
        ).readSamples(frameRange: 0..<88_002)
        #expect(samples.count == 88_002)
        #expect(samples[..<88_000].allSatisfy { $0 == 0 })
        #expect(Array(samples[88_000...]) == [0.25, -0.5])
    }

    @Test func testUnknownOutputStateIsTerminal() throws {
        let harness = try makeIngress(loopback: true)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 2, error: 0)
        #expect(harness.ingress.failure == .unknownOutput)
    }

    @Test func testNativeHealthFailureRetainsHRESULT() throws {
        let harness = try makeIngress(loopback: true)
        let hresult = Int32(bitPattern: 0x88890004)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 0, error: hresult)
        #expect(harness.ingress.failure == .native)
        #expect(harness.ingress.nativeErrorCode == hresult)
    }

    @Test func testHeartbeatStallIsDetectedAtThreeSeconds() throws {
        let harness = try makeIngress(loopback: true, startMillis: 10_000)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 0, error: 0)
        #expect(harness.ingress.poll(now: 12.999) == nil)
        #expect(harness.ingress.poll(now: 13.0) == .workerStall)
    }

    @Test func testHeartbeatsWithoutFirstBufferTimeOutForBothSources() throws {
        for loopback in [false, true] {
            let harness = try makeIngress(loopback: loopback, startMillis: 10_000)
            harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 0, error: 0)
            harness.clock.setMillis(12_999)
            harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 0, error: 0)
            #expect(harness.ingress.poll(now: 12.999) == nil)
            harness.clock.setMillis(13_000)
            harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 0, error: 0)
            #expect(!harness.ingress.isReady)
            #expect(harness.ingress.poll(now: 13.0) == .workerStall)
        }
    }

    @Test func testEarlierConsumerClockSnapshotDoesNotFailHeartbeatRace() throws {
        let harness = try makeIngress(loopback: true, startMillis: 10_000)
        harness.clock.setMillis(12_000)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 0, error: 0)
        #expect(harness.ingress.poll(now: 11.5) == nil)
        #expect(harness.ingress.failure == nil)
    }

    @Test func testActiveOutputWithoutPacketsFailsAfterThreeSeconds() throws {
        let harness = try makeIngress(loopback: true, startMillis: 10_000)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        harness.clock.setMillis(11_500)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        harness.clock.setMillis(13_000)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        #expect(harness.ingress.failure == .activeOutputStall)
    }

    @Test func testQuietPlaybackStateCyclePreservesPCMAndRestartsActiveWatchdog() throws {
        // A quiet render session may stop loopback packets, deliver zero PCM, or flag SILENT.
        let quietPacketFlags: [UInt32?] = [nil, 0, 2]
        for quietFlags in quietPacketFlags {
            let harness = try makeIngress(sampleRate: 16_000, loopback: true, ringCapacity: 1_024)
            harness.ingress.health(watermarkQPC100ns: qpc(0), outputState: 1, error: 0)
            receive(
                harness.ingress, samples: [Float](repeating: 0.25, count: 160),
                frameCount: 160, sampleRate: 16_000
            )

            for tick in 1...40 {
                if let quietFlags {
                    // Match native ordering: drain packets before publishing the health notice.
                    for period in max(1, (tick - 1) * 10)..<(tick * 10) {
                        harness.clock.setMillis(10_000 + Int64(period * 10))
                        receive(
                            harness.ingress,
                            samples: quietFlags == 2 ? nil : [Float](repeating: 0, count: 160),
                            frameCount: 160, sampleRate: 16_000, flags: quietFlags,
                            devicePosition: UInt64(period * 160),
                            qpc100ns: qpc(period * 160, sampleRate: 16_000)
                        )
                    }
                }
                harness.clock.setMillis(10_000 + Int64(tick * 100))
                harness.ingress.health(
                    watermarkQPC100ns: qpc(tick * 1_600, sampleRate: 16_000),
                    outputState: 0, error: 0
                )
                #expect(harness.ingress.failure == nil)
            }

            // Four seconds since the first active notice must not poison the resumed watchdog.
            harness.ingress.health(
                watermarkQPC100ns: qpc(64_000, sampleRate: 16_000), outputState: 1, error: 0
            )
            #expect(harness.ingress.failure == nil)
            harness.clock.setMillis(14_100)
            receive(
                harness.ingress, samples: [Float](repeating: 0.75, count: 160),
                frameCount: 160, sampleRate: 16_000,
                devicePosition: quietFlags == nil ? 160 : 64_000,
                qpc100ns: qpc(65_600, sampleRate: 16_000)
            )
            harness.ingress.health(
                watermarkQPC100ns: qpc(65_600, sampleRate: 16_000), outputState: 1, error: 0
            )

            let blocks = drain(harness.ring)
            #expect(harness.ingress.failure == nil)
            #expect(harness.sink.lastEndFrame == 65_760)
            #expect(harness.ring.dropoutCount == 0)
            #expect(harness.ring.overflowCount == 0)
            #expect(harness.sink.invalidBufferCount.load(ordering: .relaxed) == 0)
            #expect(blocks.allSatisfy { $0.gap == nil && $0.gapBefore == nil })
            #expect(blocks.flatMap(\.samples) == [Float](repeating: 0.25, count: 160)
                + [Float](repeating: 0, count: 65_440)
                + [Float](repeating: 0.75, count: 160))

            // Healthy callbacks continue, but genuinely missing active PCM still fails at 3 s.
            for tick in 1...30 {
                harness.clock.setMillis(14_100 + Int64(tick * 100))
                harness.ingress.health(
                    watermarkQPC100ns: qpc(65_600 + tick * 1_600, sampleRate: 16_000),
                    outputState: 1, error: 0
                )
                #expect(harness.ingress.failure == (tick == 30 ? .activeOutputStall : nil))
            }
        }
    }

    @Test func testIdleTransitionChecksActiveStarvationAtThreeSecondBoundary() throws {
        for idleMillis in [Int64(12_999), Int64(13_000)] {
            let harness = try makeIngress(loopback: true, startMillis: 10_000)
            harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
            harness.clock.setMillis(11_500)
            harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
            harness.clock.setMillis(idleMillis)
            harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 0, error: 0)

            #expect(harness.ingress.failure == (idleMillis == 12_999 ? nil : .activeOutputStall))
            #expect(harness.sink.lastEndFrame == 0)
            #expect(drain(harness.ring).isEmpty)
        }
    }

    @Test func testKnownMissingPacketDoesNotResetActiveOutputWatchdog() throws {
        let harness = try makeIngress(sampleRate: 16_000, loopback: true)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 0, error: 0)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        harness.clock.setMillis(11_500)
        receive(
            harness.ingress, samples: nil, frameCount: 160, sampleRate: 16_000,
            flags: 8, qpc100ns: 10_000_000
        )
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        #expect(harness.ingress.failure == nil)
        harness.clock.setMillis(13_000)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        #expect(harness.ingress.failure == .activeOutputStall)
    }

    @Test func testBurstTailArrivingAfterCommittedIdleSilenceAppendsPCM() throws {
        let harness = try makeIngress(loopback: true, ringCapacity: 128)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        let pcm = [Float](repeating: 0.5, count: 512)
        for index in 0..<78 {
            receive(
                harness.ingress, samples: pcm, frameCount: 512,
                devicePosition: UInt64(index * 512),
                qpc100ns: qpc(index * 512)
            )
        }
        harness.clock.setMillis(11_000)
        harness.ingress.health(watermarkQPC100ns: 20_000_000, outputState: 0, error: 0)
        let committedTail = harness.sink.lastEndFrame
        for index in 78..<90 {
            receive(
                harness.ingress, samples: pcm, frameCount: 512,
                devicePosition: UInt64(index * 512),
                qpc100ns: qpc(index * 512)
            )
        }
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(committedTail == 39_936)
        #expect(harness.sink.lastEndFrame == 46_080)
        #expect(harness.ring.dropoutCount == 0)
        #expect(blocks.allSatisfy { $0.gap == nil && $0.gapBefore == nil })
        #expect(blocks.flatMap(\.samples) == [Float](repeating: 0.5, count: 46_080))
    }

    @Test func testTailThatNeverArrivesBecomesOneHealthGapAfterGrace() throws {
        let harness = try makeIngress(loopback: true, startMillis: 10_000)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        receive(
            harness.ingress, samples: [Float](repeating: 0.5, count: 512),
            frameCount: 512, packetFrames: 512
        )
        harness.clock.setMillis(11_000)
        harness.ingress.health(watermarkQPC100ns: 20_000_000, outputState: 0, error: 0)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 36_000)
        #expect(drain(harness.ring).compactMap(\.gap) == [
            AudioGap(startFrame: 512, frameCount: 35_488, reason: .invalidBuffer)
        ])
    }

    @Test func testLatePCMAfterCommittedMissingTailAppendsWithoutDuplicatingGap() throws {
        let harness = try makeIngress(sampleRate: 16_000, loopback: true)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        for index in 0..<2 {
            receive(
                harness.ingress, samples: [Float](repeating: 0.25, count: 512),
                frameCount: 512, sampleRate: 16_000,
                devicePosition: UInt64(index * 512),
                qpc100ns: qpc(index * 512, sampleRate: 16_000)
            )
        }
        harness.clock.setMillis(10_500)
        harness.ingress.health(
            watermarkQPC100ns: qpc(10_024, sampleRate: 16_000), outputState: 0, error: 0
        )
        #expect(harness.sink.lastEndFrame == 6_024)
        receive(
            harness.ingress, samples: [Float](repeating: 0.75, count: 160),
            frameCount: 160, sampleRate: 16_000, devicePosition: 1_024,
            qpc100ns: qpc(6_000, sampleRate: 16_000)
        )
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 6_184)
        #expect(blocks.compactMap(\.gap) == [
            AudioGap(startFrame: 1_024, frameCount: 5_000, reason: .invalidBuffer)
        ])
        #expect(blocks.flatMap(\.samples) == [Float](repeating: 0.25, count: 1_024)
            + [Float](repeating: 0.75, count: 160))
    }

    @Test func testLateQPCAfterRepeatedIdleTicksAddsSilenceNotMissing() throws {
        let harness = try makeIngress(sampleRate: 16_000, loopback: true)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 0, error: 0)
        harness.clock.setMillis(10_500)
        harness.ingress.health(
            watermarkQPC100ns: qpc(12_000, sampleRate: 16_000), outputState: 0, error: 0
        )
        let settledTail = harness.sink.lastEndFrame
        #expect(settledTail == 8_000)
        receive(
            harness.ingress, samples: [0.75], frameCount: 1, sampleRate: 16_000,
            qpc100ns: qpc(Int(settledTail) + 169, sampleRate: 16_000)
        )
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == settledTail + 170)
        #expect(harness.ring.dropoutCount == 0)
        #expect(blocks.compactMap(\.gap).isEmpty)
        let samples = blocks.flatMap(\.samples)
        #expect(samples.count == Int(settledTail) + 170)
        #expect(samples[..<Int(settledTail) ].allSatisfy { $0 == 0 })
        #expect(samples[Int(settledTail)..<(Int(settledTail) + 169)].allSatisfy { $0 == 0 })
        #expect(samples.last == 0.75)
    }

    @Test func testIdleEvidenceSurvivesActiveHealthThenCompletesOnce() throws {
        let harness = try makeIngress(sampleRate: 16_000, loopback: true)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 0, error: 0)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        receive(
            harness.ingress, samples: [Float](repeating: 0.25, count: 480),
            frameCount: 480, sampleRate: 16_000,
            devicePosition: 0, qpc100ns: qpc(480, sampleRate: 16_000)
        )
        receive(
            harness.ingress, samples: [Float](repeating: 0.75, count: 480),
            frameCount: 480, sampleRate: 16_000, devicePosition: 960,
            qpc100ns: qpc(1_440, sampleRate: 16_000)
        )
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 1_920)
        #expect(drain(harness.ring).compactMap(\.gap) == [
            AudioGap(startFrame: 960, frameCount: 480, reason: .missingCallback)
        ])
    }

    @Test func testLateResumePacketPreservesActiveTailLossAfterIdleObservation() throws {
        let harness = try makeIngress(sampleRate: 16_000, loopback: true)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 0, error: 0)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)

        harness.clock.setMillis(10_500)
        receive(
            harness.ingress, samples: [Float](repeating: 0.75, count: 160),
            frameCount: 160, sampleRate: 16_000,
            qpc100ns: qpc(8_000, sampleRate: 16_000)
        )
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 8_160)

        harness.ingress.health(
            watermarkQPC100ns: qpc(16_000, sampleRate: 16_000), outputState: 0, error: 0
        )
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 12_000)
        #expect(blocks.compactMap(\.gap) == [
            AudioGap(startFrame: 8_160, frameCount: 3_840, reason: .invalidBuffer)
        ])
        #expect(blocks.flatMap(\.samples) == [Float](repeating: 0, count: 8_000)
            + [Float](repeating: 0.75, count: 160))
    }

    @Test func testSilentFragmentCompletionConsumesIdleEvidenceBeforeActiveLoss() throws {
        let harness = try makeIngress(sampleRate: 16_000, loopback: true)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 0, error: 0)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        for offset in [0, 240] {
            receive(
                harness.ingress, samples: nil, frameCount: 240, sampleRate: 16_000,
                flags: 2, devicePosition: 0,
                qpc100ns: qpc(480, sampleRate: 16_000),
                packetOffset: offset, packetFrames: 480
            )
        }
        receive(
            harness.ingress, samples: [Float](repeating: 0.75, count: 480),
            frameCount: 480, sampleRate: 16_000, devicePosition: 960,
            qpc100ns: qpc(1_440, sampleRate: 16_000)
        )
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 1_920)
        #expect(blocks.compactMap(\.gap) == [
            AudioGap(startFrame: 960, frameCount: 480, reason: .missingCallback)
        ])
        #expect(blocks.flatMap(\.samples) == [Float](repeating: 0, count: 960)
            + [Float](repeating: 0.75, count: 480))
    }

    @Test func testIdleResumeAppendsAtTailAcrossRatesFlagsAndDevicePositions() throws {
        for sampleRate in [44_100.0, 48_000.0] {
            let period = Int(sampleRate / 100)
            for flags in UInt32(0)...UInt32(3) {
                for position in [UInt64(100), UInt64(100 + Int(sampleRate)), UInt64(0)] {
                    let harness = try makeIngress(
                        sampleRate: sampleRate, loopback: true, ringCapacity: 128
                    )
                    receive(
                        harness.ingress, samples: [Float](repeating: 0.25, count: period),
                        frameCount: period, sampleRate: sampleRate, devicePosition: 100,
                        qpc100ns: qpc(0, sampleRate: sampleRate)
                    )
                    harness.clock.setMillis(10_500)
                    harness.ingress.health(
                        watermarkQPC100ns: qpc(Int(sampleRate), sampleRate: sampleRate),
                        outputState: 0, error: 0
                    )
                    let tailBeforeResume = harness.sink.lastEndFrame
                    let resumeHost = Int(tailBeforeResume) + 169
                    receive(
                        harness.ingress,
                        samples: flags & 2 == 0 ? [Float](repeating: 0.75, count: period) : nil,
                        frameCount: period, sampleRate: sampleRate, flags: flags,
                        devicePosition: position,
                        qpc100ns: qpc(resumeHost, sampleRate: sampleRate)
                    )
                    let blocks = drain(harness.ring)
                    let samples = blocks.flatMap(\.samples)
                    #expect(harness.ingress.failure == nil)
                    #expect(harness.sink.lastEndFrame == tailBeforeResume + 169 + Int64(period))
                    #expect(harness.ring.dropoutCount == 0)
                    #expect(harness.ring.overflowCount == 0)
                    #expect(blocks.allSatisfy { $0.gap == nil && $0.gapBefore == nil })
                    #expect(samples.count == Int(tailBeforeResume) + 169 + period)
                    #expect(samples[..<period].allSatisfy { $0 == 0.25 })
                    #expect(samples[period..<(Int(tailBeforeResume) + 169)].allSatisfy { $0 == 0 })
                    let resumed = samples[(Int(tailBeforeResume) + 169)...]
                    #expect(resumed.count == period)
                    #expect(resumed.allSatisfy { $0 == (flags & 2 == 0 ? 0.75 : 0) })
                }
            }
        }
    }

    @Test func testLoopbackResumesAfterIdleWithoutDiscontinuityFlag() throws {
        let harness = try makeIngress(loopback: true, ringCapacity: 256)
        receive(
            harness.ingress, samples: [Float](repeating: 0.25, count: 480),
            frameCount: 480, devicePosition: 0
        )
        harness.clock.setMillis(11_000)
        harness.ingress.health(watermarkQPC100ns: 20_000_000, outputState: 0, error: 0)
        // Two seconds of idle: QPC advanced, the device position advanced only by delivered frames.
        receive(
            harness.ingress, samples: [Float](repeating: 0.75, count: 480),
            frameCount: 480, devicePosition: 480, qpc100ns: 30_000_000
        )

        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 96_480)
        #expect(harness.ring.overflowCount == 0)
        #expect(harness.ring.dropoutCount == 0)
        #expect(harness.sink.invalidBufferCount.load(ordering: .relaxed) == 0)
        let blocks = drain(harness.ring)
        #expect(blocks.allSatisfy { $0.gap == nil && $0.gapBefore == nil })
        let samples = blocks.flatMap(\.samples)
        #expect(samples.count == 96_480)
        #expect(samples[..<480].allSatisfy { $0 == 0.25 })
        #expect(samples[480..<96_000].allSatisfy { $0 == 0 })
        #expect(samples[96_000..<96_480].allSatisfy { $0 == 0.75 })
    }

    @Test func testIdleResumeAtThreeSecondBoundaryUsesSuspendedFailure() throws {
        for uncoveredFrames in [47_999, 48_000] {
            let harness = try makeIngress(sampleRate: 16_000, loopback: true)
            receive(harness.ingress, samples: [0.25], frameCount: 1, sampleRate: 16_000)
            harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 0, error: 0)
            receive(
                harness.ingress, samples: [0.75], frameCount: 1, sampleRate: 16_000,
                devicePosition: 1,
                qpc100ns: qpc(1 + uncoveredFrames, sampleRate: 16_000)
            )
            if uncoveredFrames < 48_000 {
                #expect(harness.ingress.failure == nil)
                #expect(harness.sink.lastEndFrame == Int64(2 + uncoveredFrames))
                #expect(drain(harness.ring).compactMap(\.gap).isEmpty)
            } else {
                #expect(harness.ingress.failure == .suspended)
                #expect(harness.sink.lastEndFrame == 1)
                #expect(drain(harness.ring).flatMap(\.samples) == [0.25])
            }
        }
    }

    @Test func testInvalidHealthWatermarkDefersIdleBoundaryUntilValidNotice() throws {
        let harness = try makeIngress(sampleRate: 16_000, loopback: true)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        receive(
            harness.ingress, samples: [0.25], frameCount: 1, sampleRate: 16_000,
            qpc100ns: 10_000_000
        )
        _ = drain(harness.ring)
        harness.clock.setMillis(10_500)
        harness.ingress.health(watermarkQPC100ns: 9_999_999, outputState: 0, error: 0)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 1)
        #expect(drain(harness.ring).isEmpty)

        harness.clock.setMillis(11_000)
        let validWatermark = qpc(12_000, sampleRate: 16_000)
        harness.ingress.health(watermarkQPC100ns: validWatermark, outputState: 0, error: 0)
        let first = drain(harness.ring)
        harness.ingress.health(watermarkQPC100ns: validWatermark, outputState: 0, error: 0)
        let repeated = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 8_000)
        #expect(first.compactMap(\.gap) == [
            AudioGap(startFrame: 1, frameCount: 7_999, reason: .invalidBuffer)
        ])
        #expect(repeated.compactMap(\.gap).isEmpty)
    }

    @Test func testHealthyDeliveryCanCommitAnActiveTailLargerThanThreeSeconds() throws {
        let harness = try makeIngress(sampleRate: 16_000, loopback: true)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        receive(
            harness.ingress, samples: [0.25], frameCount: 1, sampleRate: 16_000,
            qpc100ns: 10_000_000
        )
        harness.clock.setMillis(10_100)
        harness.ingress.health(
            watermarkQPC100ns: qpc(80_001, sampleRate: 16_000), outputState: 0, error: 0
        )
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 76_001)
        #expect(drain(harness.ring).compactMap(\.gap) == [
            AudioGap(startFrame: 1, frameCount: 76_000, reason: .invalidBuffer)
        ])
    }

    @Test func testAllZeroPacketIsValidAndSustainedSilenceUsesCaptureHealth() throws {
        let harness = try makeIngress(startMillis: 10_000)
        receive(harness.ingress, samples: [0, 0, 0, 0], frameCount: 4)
        #expect(harness.ingress.failure == nil)
        #expect(harness.ingress.isReady)
        #expect(harness.sink.lastEndFrame == 4)
        let silentSince = harness.sink.silentSinceMillis.load(ordering: .acquiring)
        #expect(silentSince > 0)
        #expect(!CaptureHealth.isSilent(silentSinceMillis: silentSince, now: 39.999))
        #expect(CaptureHealth.isSilent(silentSinceMillis: silentSince, now: 40.0))
    }

    @Test func testKnownMissingExtentUsesInvalidBufferReason() throws {
        let harness = try makeIngress()
        receive(
            harness.ingress, samples: nil, frameCount: 3, flags: 8,
            devicePosition: 200, qpc100ns: 10_000_000
        )
        let block = try #require(harness.ring.pop())
        #expect(block.gap == AudioGap(startFrame: 0, frameCount: 3, reason: .invalidBuffer))
        #expect(harness.sink.invalidBufferCount.load(ordering: .relaxed) == 1)
    }

    @Test func testHealthGapDoesNotReusePreviousPacketEvidence() throws {
        let harness = try makeIngress(sampleRate: 16_000, loopback: true)
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        receive(harness.ingress, samples: nil, frameCount: 160, sampleRate: 16_000, flags: 3)
        harness.clock.setMillis(11_000)
        harness.ingress.health(watermarkQPC100ns: 20_000_000, outputState: 0, error: 0)
        let evidence = harness.ingress.takeGapDiagnostics()
        #expect(evidence.count == 1)
        let details = try #require(evidence.first)
        #expect(details.check == .activeTail)
        #expect(details.startFrame == 160)
        #expect(details.endFrame == 12_000)
        #expect(details.qpcDeltaFrames == nil)
        #expect(details.deviceDeltaFrames == nil)
        #expect(details.packetFlags == 0)
        #expect(details.fromHealth)
        #expect(details.readLagMilliseconds == nil)
        let message = WindowsCaptureSource.describeGapDiagnostic(details, sampleRate: 16_000)
        #expect(message.contains("qpcDeltaFrames: unavailable, deviceDeltaFrames: unavailable"))
        #expect(message.contains("packetFlags: unavailable"))
        #expect(message.contains("readLagMs: unavailable"))
        #expect(message.contains("origin: health"))
        #expect(harness.ring.dropoutCount == 1)
    }

    @Test func testGapDiagnosticsOverflowDoesNotStopAndReportsDropsOnce() throws {
        let harness = try makeIngress(sampleRate: 16_000, ringCapacity: 256)
        for index in 0..<65 {
            receive(
                harness.ingress, samples: nil, frameCount: 1, sampleRate: 16_000,
                flags: 8, devicePosition: UInt64(index),
                qpc100ns: qpc(index, sampleRate: 16_000)
            )
        }
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 65)
        #expect(harness.ring.dropoutCount == 65)
        #expect(harness.ingress.takeGapDiagnostics().count == 64)
        #expect(harness.ingress.takeDroppedGapDiagnosticCount() == 1)
        #expect(harness.ingress.takeDroppedGapDiagnosticCount() == 0)
    }

    @Test func testOverflowPreservesRingTail() throws {
        let harness = try makeIngress(
            ringCapacity: 1, blockFrameCapacity: 2, sinkFrameCapacity: 2
        )
        receive(harness.ingress, samples: [1, 2, 3, 4], frameCount: 4)
        harness.ring.finish(tailFrame: harness.sink.lastEndFrame)
        #expect(harness.sink.lastEndFrame == 4)
        #expect(harness.ring.tailFrame == 4)
        #expect(harness.ring.overflowCount == 1)
        #expect(harness.ring.trailingGap?.startFrame == 2)
        #expect(harness.ring.trailingGap?.frameCount == 2)
    }

    @Test func testStartupLateQPCAndSnapBackKeepAllPCM() throws {
        let harness = try makeIngress(loopback: true)
        for (index, hostFrame) in [0, 649, 960].enumerated() {
            receive(
                harness.ingress, samples: [Float](repeating: 0.75, count: 480), frameCount: 480,
                devicePosition: UInt64(index * 480), qpc100ns: qpc(hostFrame)
            )
        }
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 1_440)
        #expect(harness.ingress.takeGapDiagnostics().isEmpty)
        #expect(blocks.compactMap(\.gap).isEmpty)
        #expect(blocks.flatMap(\.samples) == [Float](repeating: 0.75, count: 1_440))
        #expect(harness.ring.dropoutCount == 0)
    }

    @Test func testRealDropoutProducesThreeExactMissingCallbackSpans() throws {
        let harness = try makeIngress(loopback: true)
        let positions: [UInt64] = [0, 1_440, 1_920, 2_880, 3_360, 4_320]
        let hosts = [0, 1_440, 1_920, 2_881, 3_361, 4_322]
        let flags: [UInt32] = [0, 1, 0, 1, 0, 1]
        for index in positions.indices {
            receive(
                harness.ingress, samples: [Float](repeating: Float(index + 1), count: 480),
                frameCount: 480, flags: flags[index], devicePosition: positions[index],
                qpc100ns: qpc(hosts[index])
            )
        }
        let blocks = drain(harness.ring)
        let losses = blocks.compactMap(\.gap)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 4_800)
        #expect(blocks.flatMap(\.samples).count == 2_880)
        #expect(losses.map(\.frameCount) == [960, 480, 480])
        #expect(losses.allSatisfy { $0.reason == .missingCallback })
        #expect(losses.map(\.startFrame) == [480, 2_400, 3_840])
    }

    @Test func testActiveGapRuleStrictPeriodAndDeviceCorroborationBoundaries() throws {
        let cases: [(deviceGap: Int, qpcExcess: Int, expected: Int)] = [
            (0, 479, 0), (0, 480, 480), (0, 481, 481),
            (121, 600, 121), (120, 600, 600),
            (481, 0, 0), (960, 0, 0)
        ]
        for activeHealth in [false, true] {
            for flags in [UInt32(0), UInt32(1)] {
                for boundary in cases {
                    let harness = try makeIngress(loopback: true)
                    if activeHealth {
                        harness.ingress.health(
                            watermarkQPC100ns: 10_000_000, outputState: 1, error: 0
                        )
                    }
                    receive(
                        harness.ingress, samples: [Float](repeating: 0.25, count: 480),
                        frameCount: 480
                    )
                    receive(
                        harness.ingress, samples: [Float](repeating: 0.75, count: 480), frameCount: 480,
                        flags: flags,
                        devicePosition: UInt64(480 + boundary.deviceGap),
                        qpc100ns: qpc(480 + boundary.qpcExcess)
                    )
                    let blocks = drain(harness.ring)
                    #expect(harness.ingress.failure == nil)
                    #expect(harness.sink.lastEndFrame == Int64(960 + boundary.expected))
                    #expect(blocks.flatMap(\.samples) == [Float](repeating: 0.25, count: 480)
                        + [Float](repeating: 0.75, count: 480))
                    #expect(blocks.compactMap(\.gap).map(\.frameCount)
                        == (boundary.expected == 0 ? [] : [Int64(boundary.expected)]))
                    #expect(blocks.compactMap(\.gap).allSatisfy { $0.reason == .missingCallback })
                }
            }
        }
    }

    @Test func testWholePacketPeriodNotFragmentOrCallbackSizeSetsThreshold() throws {
        for qpcExcess in [959, 960] {
            let harness = try makeIngress(loopback: true)
            let firstPacket = [Float](repeating: 0.25, count: 960)
            receive(
                harness.ingress, samples: Array(firstPacket[..<512]), frameCount: 512,
                devicePosition: 0, qpc100ns: qpc(0), packetOffset: 0, packetFrames: 960
            )
            receive(
                harness.ingress, samples: Array(firstPacket[512...]), frameCount: 448,
                devicePosition: 0, qpc100ns: qpc(0), packetOffset: 512, packetFrames: 960
            )
            receive(
                harness.ingress, samples: [0.75], frameCount: 1,
                devicePosition: 960, qpc100ns: qpc(960 + qpcExcess)
            )
            let blocks = drain(harness.ring)
            let expectedGap = qpcExcess == 960 ? 960 : 0
            #expect(harness.ingress.failure == nil)
            #expect(harness.sink.lastEndFrame == Int64(961 + expectedGap))
            #expect(blocks.flatMap(\.samples).count == 961)
            #expect(blocks.compactMap(\.gap).map(\.frameCount)
                == (expectedGap == 0 ? [] : [Int64(expectedGap)]))
        }
    }

    @Test func testRepeatedSubperiodDriftDoesNotAccumulateIntoLoss() throws {
        let harness = try makeIngress(loopback: true)
        for index in 0..<4 {
            receive(
                harness.ingress, samples: [Float](repeating: 0.25, count: 480), frameCount: 480,
                flags: index == 1 ? 1 : 0,
                devicePosition: UInt64(index * 480), qpc100ns: qpc(index * 959)
            )
        }
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 1_920)
        #expect(harness.ring.dropoutCount == 0)
        #expect(blocks.compactMap(\.gap).isEmpty)
        #expect(blocks.flatMap(\.samples) == [Float](repeating: 0.25, count: 1_920))
    }

    @Test func testUnflaggedMicrophonePeriodJumpIsMissingNotTerminal() throws {
        let harness = try makeIngress(loopback: false)
        receive(harness.ingress, samples: [Float](repeating: 0.25, count: 480), frameCount: 480)
        receive(
            harness.ingress, samples: [Float](repeating: 0.75, count: 480), frameCount: 480,
            devicePosition: 480, qpc100ns: qpc(960)
        )
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 1_440)
        #expect(blocks.compactMap(\.gap) == [
            AudioGap(startFrame: 480, frameCount: 480, reason: .missingCallback)
        ])
        #expect(blocks.flatMap(\.samples) == [Float](repeating: 0.25, count: 480)
            + [Float](repeating: 0.75, count: 480))
    }

    @Test func testInferredActiveGapAtThreeSecondsFailsForBothSources() throws {
        for loopback in [false, true] {
            let harness = try makeIngress(loopback: loopback)
            receive(harness.ingress, samples: [Float](repeating: 0.25, count: 480), frameCount: 480)
            receive(
                harness.ingress, samples: [0.75], frameCount: 1,
                devicePosition: 480,
                qpc100ns: qpc(480 + 144_000)
            )
            #expect(harness.ingress.failure == .activeOutputStall)
            #expect(harness.sink.lastEndFrame == 480)
            #expect(drain(harness.ring).flatMap(\.samples) == [Float](repeating: 0.25, count: 480))
        }
    }

    @Test func testPositivePreEpochQPCDoesNotInventTheNextActiveGap() throws {
        let harness = try makeIngress(loopback: true)
        receive(
            harness.ingress, samples: [0.25], frameCount: 1,
            qpc100ns: 9_999_999
        )
        receive(
            harness.ingress, samples: [0.5], frameCount: 1,
            devicePosition: 1, qpc100ns: qpc(10_000)
        )
        receive(
            harness.ingress, samples: [0.75], frameCount: 1,
            devicePosition: 2, qpc100ns: qpc(10_001)
        )
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 3)
        #expect(blocks.compactMap(\.gap).isEmpty)
        #expect(blocks.flatMap(\.samples) == [0.25, 0.5, 0.75])
    }

    @Test func testRawQPCRegressionWithinOneRoundedFrameReseedsBeforeIdlePrefix() throws {
        let harness = try makeIngress(sampleRate: 16_000, loopback: true)
        let roundedFrameQPC = qpc(8_000, sampleRate: 16_000)
        receive(
            harness.ingress, samples: [0.25], frameCount: 1, sampleRate: 16_000,
            devicePosition: 0, qpc100ns: 0
        )
        receive(
            harness.ingress, samples: [0.5], frameCount: 1, sampleRate: 16_000,
            devicePosition: 1, qpc100ns: roundedFrameQPC + 100
        )
        receive(
            harness.ingress, samples: [0.75], frameCount: 1, sampleRate: 16_000,
            devicePosition: 2, qpc100ns: roundedFrameQPC + 98
        )
        harness.ingress.health(
            watermarkQPC100ns: roundedFrameQPC, outputState: 0, error: 0
        )
        receive(
            harness.ingress, samples: [-0.5], frameCount: 1, sampleRate: 16_000,
            devicePosition: 3, qpc100ns: roundedFrameQPC + 99
        )

        let blocks = drain(harness.ring)
        let samples = blocks.flatMap(\.samples)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 8_001)
        #expect(blocks.compactMap(\.gap).isEmpty)
        try #require(samples.count == 8_001)
        #expect(Array(samples.prefix(3)) == [0.25, 0.5, 0.75])
        #expect(samples[3..<8_000].allSatisfy { $0 == 0 })
        #expect(samples[8_000] == -0.5)
        #expect(harness.ingress.takePacketDiagnosticCounts().qpcRegressions == 1)
    }

    @Test func testUnflaggedZeroQPCIsUnusableTimeAndDoesNotStopCapture() throws {
        let harness = try makeIngress(loopback: true)
        receive(
            harness.ingress, samples: [Float](repeating: 0.25, count: 480),
            frameCount: 480, devicePosition: 0, qpc100ns: 0, readQPC100ns: 0
        )
        receive(
            harness.ingress, samples: [Float](repeating: 0.5, count: 480),
            frameCount: 480, devicePosition: 480, qpc100ns: qpc(480)
        )
        receive(
            harness.ingress, samples: [Float](repeating: 0.75, count: 480),
            frameCount: 480, devicePosition: 960, qpc100ns: qpc(960)
        )
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 1_440)
        #expect(blocks.compactMap(\.gap).isEmpty)
        #expect(blocks.flatMap(\.samples) == [Float](repeating: 0.25, count: 480)
            + [Float](repeating: 0.5, count: 480)
            + [Float](repeating: 0.75, count: 480))
    }

    @Test func testAdjacentUInt64HighDevicePositionsAppendAtSinkTail() throws {
        let harness = try makeIngress(loopback: true)
        let firstPosition = UInt64.max - 960
        receive(
            harness.ingress, samples: [Float](repeating: 0.25, count: 480), frameCount: 480,
            devicePosition: firstPosition, qpc100ns: qpc(0)
        )
        receive(
            harness.ingress, samples: [Float](repeating: 0.75, count: 480), frameCount: 480,
            devicePosition: firstPosition + 480, qpc100ns: qpc(480)
        )
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 960)
        #expect(blocks.compactMap(\.gap).isEmpty)
        #expect(blocks.flatMap(\.samples) == [Float](repeating: 0.25, count: 480)
            + [Float](repeating: 0.75, count: 480))
    }

    @Test func testUInt64DeviceExtentOverflowKeepsPCMAndAcceptsReset() throws {
        let harness = try makeIngress(loopback: true)
        receive(
            harness.ingress, samples: [0.25], frameCount: 1,
            devicePosition: UInt64.max, qpc100ns: qpc(0)
        )
        receive(
            harness.ingress, samples: [0.75], frameCount: 1,
            devicePosition: 0, qpc100ns: qpc(1)
        )
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 2)
        #expect(blocks.compactMap(\.gap).isEmpty)
        #expect(blocks.flatMap(\.samples) == [0.25, 0.75])
    }

    @Test func testHugeDeviceGapWithUnusableQPCFailsBeforeNarrowing() throws {
        let harness = try makeIngress(loopback: true)
        receive(
            harness.ingress, samples: [Float](repeating: 0.25, count: 480),
            frameCount: 480, devicePosition: 0, qpc100ns: qpc(0)
        )
        receive(
            harness.ingress, samples: [Float](repeating: 0.75, count: 480),
            frameCount: 480, devicePosition: UInt64.max - 480,
            qpc100ns: 0, readQPC100ns: 0
        )
        #expect(harness.ingress.failure == .activeOutputStall)
        #expect(harness.sink.lastEndFrame == 480)
        #expect(drain(harness.ring).flatMap(\.samples)
            == [Float](repeating: 0.25, count: 480))
    }

    @Test func testTimestampErrorFlagAcceptsZeroQPCAndRecoversWithoutGap() throws {
        let harness = try makeIngress(loopback: true)
        receive(harness.ingress, samples: [Float](repeating: 0.25, count: 480), frameCount: 480)
        receive(
            harness.ingress, samples: [Float](repeating: 0.5, count: 480), frameCount: 480,
            flags: 4, devicePosition: 480, qpc100ns: 0, readQPC100ns: 0
        )
        receive(
            harness.ingress, samples: [Float](repeating: 0.75, count: 480), frameCount: 480,
            devicePosition: 960, qpc100ns: qpc(960)
        )
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 1_440)
        #expect(blocks.compactMap(\.gap).isEmpty)
        #expect(blocks.flatMap(\.samples) == [Float](repeating: 0.25, count: 480)
            + [Float](repeating: 0.5, count: 480)
            + [Float](repeating: 0.75, count: 480))
    }

    @Test func testUnflaggedZeroQPCUsesDeviceGapAndRecoversWithoutDoubleCounting() throws {
        let harness = try makeIngress(loopback: true)
        receive(harness.ingress, samples: [Float](repeating: 0.25, count: 480), frameCount: 480)
        receive(
            harness.ingress, samples: [Float](repeating: 0.5, count: 480), frameCount: 480,
            devicePosition: 960, qpc100ns: 0,
            readQPC100ns: qpc(960)
        )
        receive(
            harness.ingress, samples: [Float](repeating: 0.75, count: 480), frameCount: 480,
            devicePosition: 1_440, qpc100ns: qpc(1_440)
        )
        let diagnostics = harness.ingress.takeGapDiagnostics()
        #expect(diagnostics.count == 1)
        let details = try #require(diagnostics.first)
        #expect(details.readLagMilliseconds == nil)
        let message = WindowsCaptureSource.describeGapDiagnostic(details, sampleRate: 48_000)
        #expect(message.contains("readLagMs: unavailable"))
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 1_920)
        #expect(blocks.compactMap(\.gap) == [
            AudioGap(startFrame: 480, frameCount: 480, reason: .missingCallback)
        ])
        #expect(blocks.flatMap(\.samples) == [Float](repeating: 0.25, count: 480)
            + [Float](repeating: 0.5, count: 480)
            + [Float](repeating: 0.75, count: 480))
    }

    @Test func testTimestampErrorUsesOnlyPositiveDeviceGapAndRecoveryDoesNotDoubleCount() throws {
        let harness = try makeIngress(loopback: true)
        receive(harness.ingress, samples: [Float](repeating: 0.25, count: 480), frameCount: 480)
        let unusablePacketQPC = qpc(960)
        receive(
            harness.ingress, samples: [Float](repeating: 0.5, count: 480), frameCount: 480,
            flags: 4, devicePosition: 960,
            qpc100ns: unusablePacketQPC, readQPC100ns: unusablePacketQPC
        )
        receive(
            harness.ingress, samples: [Float](repeating: 0.75, count: 480), frameCount: 480,
            devicePosition: 1_440, qpc100ns: qpc(1_440)
        )
        let diagnostics = harness.ingress.takeGapDiagnostics()
        #expect(diagnostics.count == 1)
        let details = try #require(diagnostics.first)
        #expect(details.readLagMilliseconds == nil)
        let message = WindowsCaptureSource.describeGapDiagnostic(details, sampleRate: 48_000)
        #expect(message.contains("readLagMs: unavailable"))
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 1_920)
        #expect(blocks.compactMap(\.gap) == [
            AudioGap(startFrame: 480, frameCount: 480, reason: .missingCallback)
        ])
        #expect(blocks.flatMap(\.samples).count == 1_440)
    }

    @Test func testTimestampErrorFlagSurvivesFragmentedPacket() throws {
        let harness = try makeIngress(loopback: true)
        receive(
            harness.ingress, samples: [Float](repeating: 0.25, count: 240), frameCount: 240,
            flags: 4, devicePosition: 0, qpc100ns: 0, readQPC100ns: 0,
            packetOffset: 0, packetFrames: 480
        )
        receive(
            harness.ingress, samples: [Float](repeating: 0.25, count: 240), frameCount: 240,
            flags: 4, devicePosition: 0, qpc100ns: 0, readQPC100ns: 0,
            packetOffset: 240, packetFrames: 480
        )
        receive(
            harness.ingress, samples: [Float](repeating: 0.75, count: 480), frameCount: 480,
            devicePosition: 480, qpc100ns: qpc(480)
        )
        let blocks = drain(harness.ring)
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 960)
        #expect(blocks.compactMap(\.gap).isEmpty)
        #expect(blocks.flatMap(\.samples) == [Float](repeating: 0.25, count: 480)
            + [Float](repeating: 0.75, count: 480))
    }

    @Test func testInvalidPacketShapesAndFragmentOrderFailFast() throws {
        for kind in ["empty", "channels", "rate"] {
            let harness = try makeIngress()
            receive(harness.ingress, samples: [0.25], frameCount: 1)
            switch kind {
            case "empty":
                receive(harness.ingress, samples: nil, frameCount: 0, packetFrames: 0)
            case "channels":
                receive(harness.ingress, samples: [0.5, 0.75], frameCount: 1, channels: 2)
            default:
                receive(harness.ingress, samples: [0.5], frameCount: 1, sampleRate: 44_100)
            }
            #expect(harness.ingress.failure == .invalidPacket)
            #expect(harness.sink.lastEndFrame == 1)
            #expect(drain(harness.ring).flatMap(\.samples) == [0.25])
        }

        let fragments = try makeIngress()
        receive(
            fragments.ingress, samples: [0.25], frameCount: 1,
            packetOffset: 0, packetFrames: 2
        )
        receive(
            fragments.ingress, samples: [0.75], frameCount: 1,
            packetOffset: 2, packetFrames: 2
        )
        #expect(fragments.ingress.failure == .invalidPacket)
        #expect(fragments.sink.lastEndFrame == 1)
    }

    @Test func testNonFinitePCMIsRejectedBeforeWritingOrReadiness() throws {
        let harness = try makeIngress()
        receive(harness.ingress, samples: [0.25, .infinity], frameCount: 2)
        #expect(harness.ingress.failure == .invalidPacket)
        #expect(harness.sink.lastEndFrame == 0)
        #expect(!harness.ingress.isReady)
        #expect(harness.ingress.firstBufferQPC100ns == nil)
        #expect(drain(harness.ring).isEmpty)
    }

    @Test func testHealthMidFragmentIsInvalidPacket() throws {
        let harness = try makeIngress(loopback: true)
        receive(
            harness.ingress, samples: [0.25], frameCount: 1,
            packetOffset: 0, packetFrames: 2
        )
        harness.ingress.health(watermarkQPC100ns: 10_000_000, outputState: 1, error: 0)
        #expect(harness.ingress.failure == .invalidPacket)
        #expect(harness.sink.lastEndFrame == 1)
    }

    @Test func testInterleavedChannelsProduceOneMonoSamplePerFrame() throws {
        let harness = try makeIngress(channels: 2)
        receive(
            harness.ingress, samples: [1, -1, 0.25, 0.75], frameCount: 2, channels: 2
        )
        #expect(harness.ingress.failure == nil)
        #expect(harness.sink.lastEndFrame == 2)
        #expect(drain(harness.ring).flatMap(\.samples) == [0, 0.5])
    }
}
