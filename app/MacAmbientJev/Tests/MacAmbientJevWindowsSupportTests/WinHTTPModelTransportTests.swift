import Foundation
import MacAmbientJevCore
import MacAmbientJevHaasASR
import Testing
@testable import MacAmbientJevWindowsSupport

private let networkTestsEnabled = ProcessInfo.processInfo.environment["MAC_AMBIENT_JEV_NETWORK_TESTS"] == "1"

private func tokenizerFixture() throws -> (entry: ModelManifestEntry, file: ModelManifestFile, url: URL) {
    let manifest = try HaasASRModel.manifest()
    let file = try #require(manifest.files.first { $0.role == "tokenizer" })
    let entry = ModelManifestEntry(repository: manifest.repository, commit: manifest.commit, files: [file])
    let url = try #require(URL(string: "https://huggingface.co/\(entry.repository)/resolve/\(entry.commit)/\(file.name)"))
    return (entry, file, url)
}

private final class LastProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ModelDownloadProgress?
    func set(_ progress: ModelDownloadProgress) { lock.lock(); value = progress; lock.unlock() }
    var last: ModelDownloadProgress? { lock.lock(); defer { lock.unlock() }; return value }
}

private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: "winhttp-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

@Suite(.enabled(if: networkTestsEnabled, "MAC_AMBIENT_JEV_NETWORK_TESTS=1 でネットワークテストを有効にします"))
struct WinHTTPModelTransportTests {
    @Test func downloadsAndVerifiesTheWholeFileThroughARedirect() async throws {
        let fixture = try tokenizerFixture()
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let progress = LastProgress()
        try await ModelFetcher.fetch(into: directory, entry: fixture.entry, transport: WinHTTPModelTransport()) { progress.set($0) }
        #expect(progress.last?.bytesDone == fixture.file.byteCount)
        #expect(progress.last?.bytesTotal == fixture.file.byteCount)
    }

    @Test func resumesAPartialFileWithRange() async throws {
        let fixture = try tokenizerFixture()
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = WinHTTPModelTransport()
        let offset = fixture.file.byteCount / 2
        var head = Data()
        let first = try await transport.open(ModelDownloadRequest(url: fixture.url, startOffset: nil))
        for try await chunk in first.chunks {
            head.append(chunk.prefix(Int(offset) - head.count))
            if Int64(head.count) == offset { break }
        }
        let partial = directory.appending(path: "\(fixture.file.name).partial")
        try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        try head.write(to: partial)

        let resumed = try await transport.open(ModelDownloadRequest(url: fixture.url, startOffset: offset))
        #expect(resumed.statusCode == 206)
        #expect(resumed.contentRange == "bytes \(offset)-\(fixture.file.byteCount - 1)/\(fixture.file.byteCount)")

        try await ModelFetcher.fetch(into: directory, entry: fixture.entry, transport: transport) { _ in }
        #expect(try Data(contentsOf: directory.appending(path: fixture.file.name)).count == Int(fixture.file.byteCount))
    }

    @Test func aSlowConsumerReceivesEachByteExactlyOnce() async throws {
        let fixture = try tokenizerFixture()
        let response = try await WinHTTPModelTransport().open(ModelDownloadRequest(url: fixture.url, startOffset: nil))
        var total: Int64 = 0
        for try await chunk in response.chunks {
            total += Int64(chunk.count)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(total == fixture.file.byteCount)
    }
}

@Test func nonHTTPSURLIsRejected() async {
    let request = ModelDownloadRequest(url: URL(string: "http://huggingface.co/")!, startOffset: nil)
    do {
        _ = try await WinHTTPModelTransport().open(request)
        Issue.record("open accepted a non-https URL")
    } catch let error as WinHTTPError {
        #expect(error.call == "https required")
    } catch {
        Issue.record("unexpected error \(error)")
    }
}
