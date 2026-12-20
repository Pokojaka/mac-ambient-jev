import Foundation
#if os(Windows)
import CWindowsSession
#endif

public enum AppPathsError: Error, LocalizedError, Equatable {
    case directoryUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .directoryUnavailable(let directory):
            "保存先のシステムフォルダー（\(directory)）を取得できません"
        }
    }
}

public enum SessionsRootPolicy {
    public enum Error: Swift.Error, LocalizedError, Equatable {
        case unsafeRoot

        public var errorDescription: String? {
            "Sessions root must be a real directory, not a symlink, outside protected application data and cache roots."
        }
    }

    public static func validated(
        _ root: URL,
        protectedRoots: [URL],
        fileManager: FileManager
    ) throws -> URL {
        func resolve(_ url: URL) -> URL {
            var ancestor = url.standardizedFileURL
            var missing: [String] = []
            while !fileManager.fileExists(atPath: ancestor.path) {
                let parent = ancestor.deletingLastPathComponent()
                guard parent.path != ancestor.path else { break }
                missing.append(ancestor.lastPathComponent)
                ancestor = parent
            }
            var resolved = ancestor.resolvingSymlinksInPath().standardizedFileURL
            for component in missing.reversed() { resolved.appendPathComponent(component) }
            return resolved.standardizedFileURL
        }
        let selected = root.standardizedFileURL
        let resolvedSelected = resolve(selected)
        for protected in protectedRoots {
            let a = resolvedSelected.pathComponents.map { $0.lowercased() }
            let b = resolve(protected).pathComponents.map { $0.lowercased() }
            guard !a.starts(with: b), !b.starts(with: a) else { throw Error.unsafeRoot }
        }
        do { _ = try SessionFileAccess.isDirectoryIfPresent(selected, relativeTo: selected) }
        catch { throw Error.unsafeRoot }
        return selected
    }
}

public struct AppPaths: Sendable {
    public let applicationSupportURL: URL
    public let cacheURL: URL
    private let sessionsRootOverride: URL?

    public init(
        applicationSupportURL: URL,
        cacheURL: URL,
        sessionsRootOverride: URL?
    ) {
        self.applicationSupportURL = applicationSupportURL
        self.cacheURL = cacheURL
        self.sessionsRootOverride = sessionsRootOverride
    }

    public static func systemDefault(fileManager: FileManager) throws -> AppPaths {
        #if os(Windows)
        var pointer: UnsafeMutablePointer<UInt16>?
        guard msj_local_app_data(&pointer) == 0, let pointer else {
            throw AppPathsError.directoryUnavailable("LocalAppData")
        }
        defer { msj_free_path(pointer) }
        let local = URL(fileURLWithPath: String(decodingCString: pointer, as: UTF16.self), isDirectory: true)
        return AppPaths(applicationSupportURL: local, cacheURL: local.appending(path: "Caches"), sessionsRootOverride: nil)
        #else
        return AppPaths(
            applicationSupportURL: try userDirectory(.applicationSupportDirectory, fileManager: fileManager),
            cacheURL: try userDirectory(.cachesDirectory, fileManager: fileManager),
            sessionsRootOverride: nil
        )
        #endif
    }

    private static func userDirectory(
        _ directory: FileManager.SearchPathDirectory,
        fileManager: FileManager
    ) throws -> URL {
        guard let url = fileManager.urls(for: directory, in: .userDomainMask).first else {
            throw AppPathsError.directoryUnavailable(String(describing: directory))
        }
        return url
    }

    /// The folder under Application Support, Caches and LocalAppData that holds this app's data.
    /// The Windows shell uses the same name.
    public static let dataFolderName = "mac-ambient-jev"

    public var root: URL {
        applicationSupportURL
            .appending(path: Self.dataFolderName, directoryHint: .isDirectory)
    }

    public var sessionsRoot: URL {
        sessionsRootOverride ?? root.appending(path: "sessions", directoryHint: .isDirectory)
    }

    public var modelsRoot: URL {
        root.appending(path: "models", directoryHint: .isDirectory)
    }

    public var cachesRoot: URL {
        cacheURL
            .appending(path: Self.dataFolderName, directoryHint: .isDirectory)
    }
    #if os(macOS)
    private var sandboxContainerLibrary: URL {
        applicationSupportURL.deletingLastPathComponent()
            .appending(path: "Containers/app.mac-ambient-jev/Data/Library")
    }
    #endif

    /// The sessions folder the installed app itself writes to. The sandboxed Mac app keeps it in its
    /// container, which a process outside the sandbox must name explicitly; Windows and Linux use `sessionsRoot`.
    public var installedAppSessionsRoot: URL {
        #if os(macOS)
        sandboxContainerLibrary.appending(path: "Application Support/\(Self.dataFolderName)/sessions", directoryHint: .isDirectory)
        #else
        sessionsRoot
        #endif
    }

    public var protectedSessionsRoots: [URL] {
        #if os(macOS)
        return [
            root,
            cachesRoot,
            sandboxContainerLibrary.appending(path: "Application Support/\(Self.dataFolderName)"),
            sandboxContainerLibrary.appending(path: "Caches/\(Self.dataFolderName)")
        ]
        #else
        return [root, cachesRoot]
        #endif
    }
}
