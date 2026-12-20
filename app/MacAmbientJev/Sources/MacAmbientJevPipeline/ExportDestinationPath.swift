import Foundation

public enum ExportDestinationPathError: Error, LocalizedError, Equatable {
    case tooManySymbolicLinks(path: String)

    public var errorDescription: String? {
        switch self {
        case .tooManySymbolicLinks(let path):
            "書き出し先のシンボリックリンクをたどりきれません（\(ExportDestinationPath.maximumSymbolicLinkExpansions) 回を超えました）: \(path)"
        }
    }
}

/// Resolves a destination path the way the filesystem does: components are walked from the root, every existing
/// symbolic link (dangling ones included) is expanded before the next component is applied, and `..` removes the
/// last component of the already resolved prefix. Components that do not exist are appended unchanged.
public enum ExportDestinationPath {
    public static let maximumSymbolicLinkExpansions = 40

    public static func resolve(_ path: String) throws -> URL {
        let start = URL(fileURLWithPath: path, isDirectory: true).pathComponents
        var current = URL(fileURLWithPath: start[0], isDirectory: true)
        var pending = Array(start.dropFirst().reversed())
        var expansions = 0
        var exists = true
        while let component = pending.popLast() {
            switch component {
            case ".", "":
                continue
            case "..":
                let parent = current.deletingLastPathComponent()
                if parent.path != current.path { current = parent }
                continue
            default:
                break
            }
            let candidate = current.appending(path: component, directoryHint: .isDirectory)
            guard exists,
                  let attributes = try? FileManager.default.attributesOfItem(atPath: candidate.path) else {
                if exists { current = current.resolvingSymlinksInPath() }
                exists = false
                current = current.appending(path: component, directoryHint: .isDirectory)
                continue
            }
            guard attributes[.type] as? FileAttributeType == .typeSymbolicLink else {
                current = candidate
                continue
            }
            expansions += 1
            guard expansions <= maximumSymbolicLinkExpansions else {
                throw ExportDestinationPathError.tooManySymbolicLinks(path: path)
            }
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: candidate.path)
            if isAbsolute(target) {
                let components = URL(fileURLWithPath: target, isDirectory: true).pathComponents
                current = URL(fileURLWithPath: components[0], isDirectory: true)
                pending.append(contentsOf: components.dropFirst().reversed())
            } else {
                pending.append(contentsOf: target.split(whereSeparator: separators.contains).map(String.init).reversed())
            }
        }
        // The existing prefix is already free of links and `..`; Foundation's pass over it only fixes the platform's
        // spelling of the root (Darwin reports `/var`, not `/private/var`), so every caller names a directory one way.
        return exists ? current.resolvingSymlinksInPath() : current
    }

    #if os(Windows)
    private static let separators: Set<Character> = ["/", "\\"]
    private static func isAbsolute(_ path: String) -> Bool {
        path.hasPrefix("/") || path.hasPrefix("\\") || path.dropFirst().first == ":"
    }
    #else
    private static let separators: Set<Character> = ["/"]
    private static func isAbsolute(_ path: String) -> Bool { path.hasPrefix("/") }
    #endif
}
