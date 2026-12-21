import Foundation
import Testing
@testable import MacAmbientJevPipeline

#if !os(Windows)
@Suite(.timeLimit(.minutes(10)))
struct ExportDestinationPathTests {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "export-destination-path-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func trailingSeparatorOnRegularFileIsNotADirectory() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "regular-file")
        try Data("hello".utf8).write(to: file)

        #expect(throws: (any Error).self) { try ExportDestinationPath.resolve(file.path + "/.") }
        #expect(throws: (any Error).self) { try ExportDestinationPath.resolve(file.path + "/") }
        let error = #expect(throws: NSError.self) { try ExportDestinationPath.resolve(file.path + "/") }
        #expect(error?.code == Int(ENOTDIR))
    }

    @Test func trailingSeparatorOnSymlinkTargetRequiresDirectory() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("hello".utf8).write(to: root.appending(path: "regular-file"))
        let link = root.appending(path: "link-to-file-slash")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "regular-file/")

        let error = #expect(throws: NSError.self) { try ExportDestinationPath.resolve(link.path) }
        #expect(error?.code == Int(ENOTDIR))
    }

    @Test func trailingSeparatorOnDirectoryAndMissingPathResolves() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "dir", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let resolved = try ExportDestinationPath.resolve(directory.path + "/").url
        #expect(resolved.resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path)
        let missing = try ExportDestinationPath.resolve(root.path + "/missing/").url
        #expect(missing.lastPathComponent == "missing")
    }

    @Test func emptyPathIsRejected() {
        let error = #expect(throws: NSError.self) { try ExportDestinationPath.resolve("") }
        #expect(error?.code == Int(ENOENT))
    }
}
#endif

#if os(Windows)
import WinSDK

@Suite(.timeLimit(.minutes(10)))
struct ExportDestinationPathWindowsTests {
    @Test func trailingSeparatorOnRegularFileIsNotADirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "export-destination-path-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "regular-file")
        try Data("hello".utf8).write(to: file)

        for separator in ["\\", "/"] {
            let error = #expect(throws: NSError.self) { try ExportDestinationPath.resolve(file.path + separator) }
            #expect(error?.code == Int(ERROR_DIRECTORY))
        }
    }

    @Test func emptyPathIsRejected() {
        let error = #expect(throws: NSError.self) { try ExportDestinationPath.resolve("") }
        #expect(error?.code == Int(ERROR_PATH_NOT_FOUND))
    }
}
#endif
