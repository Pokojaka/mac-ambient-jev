import Foundation
import Synchronization
import Testing
@testable import MacAmbientJevWindowsSupport
import MacAmbientJevCore
import MacAmbientJevPipeline

private struct ReplayCorpus: Decodable { let version: Int; let cases: [ReplayCase] }
private struct ReplayCase: Decodable, Sendable, CustomTestStringConvertible {
    let id: String
    let provenance: String
    let sampleRate: Double
    let channels: Int
    let loopback: Bool
    let epochQPC100ns: UInt64
    let startMillis: Int64
    let events: [ReplayEvent]
    let expected: ReplayExpected
    var testDescription: String { id }
}
private struct SampleFill: Decodable, Sendable { let fill: Float }
private struct ReplayExpected: Decodable, Sendable {
    let stops: Bool
    let pcmFrames: Int
    let pcmFills: [Float]
    let gaps: [GapCount]
    let silenceFrames: Int?
    private enum CodingKeys: String, CodingKey { case stops, pcmFrames, pcmFills, gaps, silenceFrames }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stops = try c.decode(Bool.self, forKey: .stops)
        pcmFrames = try c.decode(Int.self, forKey: .pcmFrames)
        pcmFills = try c.decode([Float].self, forKey: .pcmFills)
        gaps = try c.decode([GapCount].self, forKey: .gaps)
        silenceFrames = try c.decode(Int?.self, forKey: .silenceFrames)
    }
}
private struct GapCount: Decodable, Sendable, Equatable { let frames: Int; let reason: AudioGapReason }
private enum ReplayEvent: Decodable, Sendable {
    case packet(millis: Int64, flags: UInt32, devicePosition: UInt64, qpc: UInt64, readQPC: UInt64, frames: Int, samples: SampleFill?)
    case health(millis: Int64, watermark: UInt64, outputState: Int32, error: Int32)
    private enum CodingKeys: String, CodingKey { case kind, millis, flags, devicePosition, qpc100ns, readQPC100ns, frames, samples, watermarkQPC100ns, outputState, error }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "packet": self = .packet(
            millis: try c.decode(Int64.self, forKey: .millis), flags: try c.decode(UInt32.self, forKey: .flags),
            devicePosition: try c.decode(UInt64.self, forKey: .devicePosition), qpc: try c.decode(UInt64.self, forKey: .qpc100ns),
            readQPC: try c.decode(UInt64.self, forKey: .readQPC100ns), frames: try c.decode(Int.self, forKey: .frames),
            samples: try c.decode(SampleFill?.self, forKey: .samples))
        case "health": self = .health(
            millis: try c.decode(Int64.self, forKey: .millis), watermark: try c.decode(UInt64.self, forKey: .watermarkQPC100ns),
            outputState: try c.decode(Int32.self, forKey: .outputState), error: try c.decode(Int32.self, forKey: .error))
        case let kind: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown replay event kind: \(kind)")
        }
    }
    var millis: Int64 {
        switch self { case .packet(let millis, _, _, _, _, _, _), .health(let millis, _, _, _): millis }
    }
}

private let replayCases: [ReplayCase] = {
    guard let url = Bundle.module.url(
        forResource: "replays", withExtension: "json", subdirectory: "Resources/LoopbackTimeline"
    ) else { fatalError("Windows capture replay corpus resource is missing") }
    do {
        let corpus = try JSONDecoder().decode(ReplayCorpus.self, from: Data(contentsOf: url))
        guard corpus.version == 1, !corpus.cases.isEmpty,
              Set(corpus.cases.map(\.id)).count == corpus.cases.count else {
            fatalError("Invalid Windows capture replay corpus version or case IDs")
        }
        return corpus.cases
    } catch { fatalError("Invalid Windows capture replay corpus: \(error)") }
}()

private final class ReplayClock: CaptureClock, @unchecked Sendable {
    private let millis: Atomic<Int64>
    init(_ value: Int64) { millis = Atomic(value) }
    func now() -> TimeInterval { Double(millis.load(ordering: .acquiring)) / 1_000 }
    func set(_ value: Int64) { millis.store(value, ordering: .releasing) }
}

private let stopsOnCurrentIngress: Set<String> = [
    "issue140-a-idle", "issue140-a-active", "issue140-b-idle", "issue140-b-active"
]

struct WindowsCaptureReplayTests {
    @Test(arguments: replayCases.map(\.id))
    func replaysCaptureCase(_ id: String) throws {
        let fixture = try #require(replayCases.first { $0.id == id })
        let clock = ReplayClock(fixture.startMillis)
        let ring = AudioBlockRing(capacity: 512, blockFrameCapacity: 512, sampleRate: fixture.sampleRate)
        let sink = TimestampedMonoSink(ring: ring, frameCapacity: 512, clock: clock, meter: nil)
        let ingress = try WindowsCaptureIngress(
            sink: sink, sampleRate: fixture.sampleRate, channels: fixture.channels,
            epochQPC100ns: fixture.epochQPC100ns, clock: clock, loopback: fixture.loopback,
            isInitialCapture: true)
        var blocks: [AudioBlock] = []
        var stop = false
        for event in fixture.events {
            clock.set(event.millis)
            switch event {
            case .packet(_, let flags, let position, let qpc, let readQPC, let frames, let samples):
                var offset = 0
                while offset < frames {
                    let count = min(512, frames - offset)
                    let packet = { (samplesPointer: UnsafePointer<Float>?) in
                        WindowsCapturePacket(
                            samples: samplesPointer, frameCount: count, channels: fixture.channels,
                            sampleRate: fixture.sampleRate, flags: flags, devicePosition: position,
                            qpc100ns: qpc, readQPC100ns: readQPC,
                            packetOffset: offset, packetFrames: frames)
                    }
                    if let samples {
                        let pcm = [Float](repeating: samples.fill, count: count * fixture.channels)
                        pcm.withUnsafeBufferPointer { ingress.receive(packet($0.baseAddress)) }
                    } else { ingress.receive(packet(nil)) }
                    offset += count
                }
            case .health(_, let watermark, let state, let error):
                ingress.health(watermarkQPC100ns: watermark, outputState: state, error: error)
            }
            if ingress.poll(now: Double(event.millis) / 1_000) != nil { stop = true }
            while let block = ring.pop() { blocks.append(block) }
        }
        ring.finish(tailFrame: sink.lastEndFrame)
        while let block = ring.pop() { blocks.append(block) }
        #expect(ring.overflowCount == 0)

        let knownFills = Set(fixture.events.compactMap { event -> Float? in
            if case .packet(_, _, _, _, _, _, let samples) = event { return samples?.fill }
            return nil
        })
        var silence = 0
        var pcmFrames = 0
        var pcmFills: [Float] = []
        var previousFill: Float?
        var gaps: [GapCount] = []
        func record(_ gap: AudioGap?) {
            guard let gap else { return }
            gaps.append(GapCount(frames: Int(gap.frameCount), reason: gap.reason))
        }
        var cursor: Int64 = 0
        for block in blocks {
            if let gap = block.gapBefore {
                if gap.startFrame > cursor {
                    gaps.append(GapCount(frames: Int(gap.startFrame - cursor), reason: .missingCallback))
                }
                record(gap)
                cursor = max(cursor, gap.endFrame)
                previousFill = nil
            }
            if block.startFrame > cursor {
                gaps.append(GapCount(frames: Int(block.startFrame - cursor), reason: .missingCallback))
                previousFill = nil
            }
            if block.gap != nil { record(block.gap); previousFill = nil }
            cursor = max(cursor, block.startFrame + block.frameCount)
            for sample in block.samples {
                if sample == 0 { silence += 1; previousFill = nil }
                else {
                    #expect(knownFills.contains(sample), "PCM sample is not a declared fill: \(sample)")
                    pcmFrames += 1
                    if previousFill != sample { pcmFills.append(sample) }
                    previousFill = sample
                }
            }
        }
        let check = {
            #expect(stop == fixture.expected.stops)
            #expect(pcmFrames == fixture.expected.pcmFrames)
            #expect(pcmFills == fixture.expected.pcmFills)
            #expect(gaps == fixture.expected.gaps)
            if let expectedSilence = fixture.expected.silenceFrames { #expect(silence == expectedSilence) }
        }
        if stopsOnCurrentIngress.contains(id) {
            withKnownIssue("#149: the current ingress stops on this real trace", isIntermittent: false) { check() }
        } else {
            check()
        }
    }
}
