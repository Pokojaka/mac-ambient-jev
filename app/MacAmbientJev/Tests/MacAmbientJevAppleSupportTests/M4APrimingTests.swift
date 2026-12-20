import AudioToolbox
import Foundation
import Testing
@testable import MacAmbientJevCore
@testable import MacAmbientJevAppleSupport

/// The same fixtures and numbers as the Windows import tests: 12,288 frames with the signal at 3,074
/// where `elst` or `iTunSMPB` names the priming, and every decoded frame (13,312, signal at 4,098) without metadata.
@Test(arguments: [
    ("windows_audio_fixture", Int64(4_096), 1_025),
    ("windows_audio_fixture_itunsmpb", Int64(4_096), 1_025),
    ("windows_audio_fixture_no_edit_metadata", Int64(4_437), 1_366),
    // HE-AAC decodes at the 24 kHz core rate; the same fixture starts 20 ms later on Windows (see docs/windows.md).
    ("windows_audio_fixture_he_aac", Int64(4_096), 1_025),
])
func m4aImportFollowsItsPrimingMetadata(name: String, canonicalFrames: Int64, canonicalOnset: Int) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let fixture = try #require(Bundle.module.url(forResource: name, withExtension: "m4a", subdirectory: "Resources"))
    let source = root.appending(path: "original.m4a")
    try FileManager.default.copyItem(at: fixture, to: source)

    let processing = root.appending(path: "processing", directoryHint: .isDirectory)
    let checkpoint = try await AudioFileTimelineBuilder(readFrameCount: 97).build(
        from: source, into: processing, sessionURL: root
    )
    #expect(checkpoint.committedFrames == canonicalFrames)
    let samples = try ProcessingTimelineReader(directory: processing, checkpoint: checkpoint, sessionURL: root)
        .readSamples(frameRange: 0..<checkpoint.committedFrames)
    let onset = try #require(samples.firstIndex(where: { abs($0) > 0.05 }))
    #expect(abs(onset - canonicalOnset) <= 2)
}

/// ALAC in M4A has no encoder priming: the import keeps every frame. The fixture is 4,000 frames at 16 kHz,
/// silent for the first 1,000 and a 440 Hz tone after.
@Test func alacM4AImportKeepsEveryFrame() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let fixture = try #require(Bundle.module.url(forResource: "alac_fixture", withExtension: "m4a", subdirectory: "Resources"))
    let source = root.appending(path: "original.m4a")
    try FileManager.default.copyItem(at: fixture, to: source)

    let processing = root.appending(path: "processing", directoryHint: .isDirectory)
    let checkpoint = try await AudioFileTimelineBuilder(readFrameCount: 97).build(
        from: source, into: processing, sessionURL: root
    )
    #expect(checkpoint.committedFrames == 4_000)
    let samples = try ProcessingTimelineReader(directory: processing, checkpoint: checkpoint, sessionURL: root)
        .readSamples(frameRange: 0..<checkpoint.committedFrames)
    let onset = try #require(samples.firstIndex(where: { abs($0) > 0.05 }))
    #expect(abs(onset - 1_000) <= 2)
}

/// A sparse M4A (about 16 KiB on disk) whose first `stsz` entry claims a 128 MiB packet: the decoder must reject it
/// with an invalid-file error instead of overflowing the per-batch byte count.
@Test func m4aWithAnOversizedPacketIsRejectedAsInvalid() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let fixture = try #require(Bundle.module.url(forResource: "windows_audio_fixture", withExtension: "m4a", subdirectory: "Resources"))
    let original = try Data(contentsOf: fixture)

    // Fixture layout: ftyp(0..<28), free(28..<36), mdat(36..<5600), moov(5600...).
    let prefix = original.subdata(in: 0..<36)
    var moov = original.subdata(in: 5600..<original.count)
    let hugePacketSize: UInt32 = 0x0800_0000
    let mdatSize: UInt32 = hugePacketSize + 0x2000
    let stsz = try #require(moov.range(of: Data("stsz".utf8)))
    let firstEntry = stsz.upperBound + 12
    for (offset, shift) in [24, 16, 8, 0].enumerated() {
        moov[firstEntry + offset] = UInt8((hugePacketSize >> UInt32(shift)) & 0xff)
    }
    var mdatHeader = Data(count: 8)
    for (offset, shift) in [24, 16, 8, 0].enumerated() {
        mdatHeader[offset] = UInt8((mdatSize >> UInt32(shift)) & 0xff)
    }
    mdatHeader.replaceSubrange(4..<8, with: Data("mdat".utf8))

    let patched = root.appending(path: "oversized-packet.m4a")
    FileManager.default.createFile(atPath: patched.path, contents: nil)
    let handle = try FileHandle(forWritingTo: patched)
    defer { try? handle.close() }
    try handle.write(contentsOf: prefix)
    try handle.write(contentsOf: mdatHeader)
    try handle.write(contentsOf: original.subdata(in: 44..<5600))
    try handle.seek(toOffset: UInt64(36) + UInt64(mdatSize))
    try handle.write(contentsOf: moov)
    try handle.close()

    let error = try #require(throws: NSError.self) {
        _ = try M4APacketDecoder(url: patched, sessionURL: root)
    }
    #expect(error.domain == NSOSStatusErrorDomain)
    #expect(error.code == Int(kAudioFileInvalidFileError))
}
