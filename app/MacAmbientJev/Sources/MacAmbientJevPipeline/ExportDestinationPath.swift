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
///
/// The walk keeps the root as an opaque string next to a stack of components. Windows spells roots in ways
/// `URL.pathComponents` cannot carry (`C:\`, `\\server\share`, `\\?\C:\`, `\\?\UNC\server\share`), and Foundation's
/// `resolvingSymlinksInPath` turns `\\?\C:\...` into `/?/C:/...`, which no filesystem call accepts for long paths.
public enum ExportDestinationPath {
    public static let maximumSymbolicLinkExpansions = 40

    public static func resolve(_ path: String) throws -> URL {
        var (root, resolved) = parse(path)
        var pending = Array(resolved.reversed())
        resolved = []
        var expansions = 0
        var exists = true
        while let component = pending.popLast() {
            switch component {
            case ".", "":
                continue
            case "..":
                _ = resolved.popLast()
                continue
            default:
                break
            }
            let candidate = join(root, resolved + [component])
            guard exists, let attributes = try? FileManager.default.attributesOfItem(atPath: candidate) else {
                if exists { (root, resolved) = parse(canonicalExisting(join(root, resolved))) }
                exists = false
                resolved.append(component)
                continue
            }
            guard attributes[.type] as? FileAttributeType == .typeSymbolicLink else {
                resolved.append(component)
                continue
            }
            expansions += 1
            guard expansions <= maximumSymbolicLinkExpansions else {
                throw ExportDestinationPathError.tooManySymbolicLinks(path: path)
            }
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: candidate)
            if isAbsolute(target) {
                let parsed = parse(target)
                root = parsed.root
                resolved = []
                pending.append(contentsOf: parsed.components.reversed())
            } else {
                pending.append(contentsOf: target.split(whereSeparator: separators.contains).map(String.init).reversed())
            }
        }
        let joined = join(root, resolved)
        return URL(fileURLWithPath: exists ? canonicalExisting(joined) : joined, isDirectory: true)
    }

    #if os(Windows)
    private static let separators: Set<Character> = ["/", "\\"]

    private static func isAbsolute(_ path: String) -> Bool {
        path.hasPrefix("/") || path.hasPrefix("\\") || path.dropFirst().first == ":"
    }

    /// Splits a path into its root and the components below it. Relative and drive-relative spellings are made
    /// absolute against the current directory first; a native `\??\` target is the same namespace as `\\?\`.
    private static func parse(_ path: String) -> (root: String, components: [String]) {
        let native = path.hasPrefix("\\??\\") ? "\\\\?\\" + path.dropFirst(4) : path
        let parts = native.split(omittingEmptySubsequences: false, whereSeparator: separators.contains).map(String.init)
        func below(_ count: Int) -> [String] { parts.dropFirst(count).filter { !$0.isEmpty } }
        if parts.count > 3, parts[0].isEmpty, parts[1].isEmpty {
            if parts[2] == "?" || parts[2] == "." {
                let isUNC = parts[3].caseInsensitiveCompare("UNC") == .orderedSame && parts.count > 5
                let count = isUNC ? 6 : 4
                return ("\\\\?\\" + parts[3..<count].joined(separator: "\\"), below(count))
            }
            return ("\\\\" + parts[2] + "\\" + parts[3], below(4))
        }
        if parts.count > 1, parts[0].count == 2, parts[0].last == ":" {
            return (parts[0], below(1))
        }
        let base = parse(FileManager.default.currentDirectoryPath)
        if parts.count > 1, parts[0].isEmpty { return (base.root, below(1)) }
        return (base.root, base.components + below(0))
    }

    private static func join(_ root: String, _ components: [String]) -> String {
        root + "\\" + components.joined(separator: "\\")
    }

    // Windows reports no alternative spelling of an existing prefix, so it is already canonical.
    private static func canonicalExisting(_ path: String) -> String { path }
    #else
    private static let separators: Set<Character> = ["/"]

    private static func isAbsolute(_ path: String) -> Bool { path.hasPrefix("/") }

    private static func parse(_ path: String) -> (root: String, components: [String]) {
        let components = URL(fileURLWithPath: path, isDirectory: true).pathComponents
        return (components[0], Array(components.dropFirst()))
    }

    private static func join(_ root: String, _ components: [String]) -> String {
        root + components.joined(separator: "/")
    }

    // The existing prefix is already free of links and `..`; Foundation's pass over it only fixes the platform's
    // spelling of the root (Darwin reports `/var`, not `/private/var`), so every caller names a directory one way.
    private static func canonicalExisting(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().path
    }
    #endif
}
