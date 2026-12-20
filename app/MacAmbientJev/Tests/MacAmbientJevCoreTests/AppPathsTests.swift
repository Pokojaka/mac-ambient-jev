import Foundation
import MacAmbientJevTestSupport
import Testing
@testable import MacAmbientJevCore

@Test
func sessionDirectoryLivesUnderApplicationSupport() {
    let support = URL(fileURLWithPath: "/tmp/support")
    let cache = URL(fileURLWithPath: "/tmp/cache")
    let paths = AppPaths(applicationSupportURL: support, cacheURL: cache, sessionsRootOverride: nil)

    #expect(paths.sessionsRoot == support.appending(path: "mac-ambient-jev/sessions", directoryHint: .isDirectory))
    #expect(paths.modelsRoot == support.appending(path: "mac-ambient-jev/models", directoryHint: .isDirectory))
}

@Test
func installedAppSessionsRootIsTheSandboxContainerOnMacAndTheSessionsRootElsewhere() {
    let library = URL(fileURLWithPath: "/Users/someone/Library")
    let paths = AppPaths(
        applicationSupportURL: library.appending(path: "Application Support", directoryHint: .isDirectory),
        cacheURL: library.appending(path: "Caches", directoryHint: .isDirectory),
        sessionsRootOverride: nil
    )

    #if os(macOS)
    #expect(paths.installedAppSessionsRoot.path
        == "/Users/someone/Library/Containers/app.mac-ambient-jev/Data/Library/Application Support/mac-ambient-jev/sessions")
    #else
    #expect(paths.installedAppSessionsRoot == paths.sessionsRoot)
    #endif
}

@Test
func sessionsRootPolicyRejectsProtectedOverlapsAndSymlinkAliases() throws {
    let fileManager = FileManager.default
    let home = fileManager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let protected = home.appending(path: "Library/Application Support/mac-ambient-jev")
    let cache = home.appending(path: "Library/Caches/mac-ambient-jev")
    let container = home.appending(path: "Library/Containers/app.mac-ambient-jev/Data/Library")
    let sandbox = container.appending(path: "Application Support/mac-ambient-jev")
    let sandboxCache = container.appending(path: "Caches/mac-ambient-jev")
    let alias = home.appending(path: "alias", directoryHint: .isDirectory)
    try fileManager.createDirectory(at: protected, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: cache, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: sandbox, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: sandboxCache, withIntermediateDirectories: true)
    try fileManager.createSymbolicLink(at: alias, withDestinationURL: protected)
    defer { try? fileManager.removeItem(at: home) }
    let protectedRoots = [protected, cache, sandbox, sandboxCache]
    let regularFile = home.appending(path: "not-a-directory")
    try Data().write(to: regularFile)
    for unsafe in [protected, protected.appending(path: "child"),
                   protected.deletingLastPathComponent(), cache, sandbox,
                   URL(fileURLWithPath: protected.path.uppercased()),
                   alias.appending(path: "not-created/yet"), regularFile] {
        #expect(throws: SessionsRootPolicy.Error.unsafeRoot) {
            try SessionsRootPolicy.validated(unsafe, protectedRoots: protectedRoots, fileManager: fileManager)
        }
    }
    let safe = home.appending(path: "scratch/sessions", directoryHint: .isDirectory)
    #expect(try SessionsRootPolicy.validated(safe, protectedRoots: protectedRoots, fileManager: fileManager).path == safe.path)
}

@Test
func sessionsRootPolicyRejectsSymlinkToUnprotectedDirectory() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let real = root.appending(path: "real-sessions")
    let link = root.appending(path: "linked-sessions")
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    #expect(throws: SessionsRootPolicy.Error.unsafeRoot) {
        try SessionsRootPolicy.validated(link, protectedRoots: [], fileManager: .default)
    }
    #expect(try SessionsRootPolicy.validated(real, protectedRoots: [], fileManager: .default).path == real.path)
    #expect(try FileManager.default.contentsOfDirectory(atPath: real.path).isEmpty)
}

@Test
func dataFolderNameEqualsTheSharedFixture() throws {
    #expect(AppPaths.dataFolderName == (try EngineLimitsFixture.load()).windowsDataFolderName, "windows_data_folder_name")
}
