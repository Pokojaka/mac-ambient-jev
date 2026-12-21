import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum ExportDestinationPathError: Error, LocalizedError, Equatable {
    case tooManySymbolicLinks(path: String)

    public var errorDescription: String? {
        switch self {
        case .tooManySymbolicLinks(let path):
            "書き出し先のシンボリックリンクをたどりきれません（\(ExportDestinationPath.maximumSymbolicLinkExpansions) 回を超えました）: \(path)"
        }
    }
}

/// A destination whose path has already been resolved by `ExportDestinationPath`.
public struct ResolvedExportDestination: Sendable {
    public let url: URL
    fileprivate init(url: URL) { self.url = url }
}

/// Resolves links while preserving the opaque filesystem root and the spelling of missing components.
public enum ExportDestinationPath {
    public static let maximumSymbolicLinkExpansions = 40
    private enum Entry { case link(String), directory, regular, other }

    /// A trailing separator on the input or on a link target demands a directory, the way `open(2)` treats it:
    /// it is kept as a final "." component, so the component before it must be a directory.
    public static func resolve(_ path: String) throws -> ResolvedExportDestination {
        guard !path.isEmpty else { throw emptyPathError() }
        var (root, components) = try parse(path)
        var pending = Array(components.reversed()), resolved: [String] = [], missingDepth = 0, expansions = 0
        while let component = pending.popLast() {
            if component.isEmpty || component == "." { continue }
            if component == ".." {
                _ = resolved.popLast()
                if missingDepth > 0 { missingDepth -= 1 }
                continue
            }
            if missingDepth > 0 { resolved.append(component); missingDepth += 1; continue }
            let candidate = join(root, resolved + [component])
            guard let entry = try typedEntry(candidate) else {
                resolved.append(component); missingDepth = 1; continue
            }
            if case .link(let target) = entry {
                expansions += 1
                guard expansions <= maximumSymbolicLinkExpansions else {
                    throw ExportDestinationPathError.tooManySymbolicLinks(path: path)
                }
                if isRootSpecifier(target) {
                    let parsed = try parse(target, relativeRoot: root)
                    root = parsed.root; resolved = []; pending.append(contentsOf: parsed.components.reversed())
                } else if isAbsolute(target) {
                    let parsed = try parse(target)
                    root = parsed.root; resolved = []; pending.append(contentsOf: parsed.components.reversed())
                } else {
                    pending.append(contentsOf: compact(
                        target.split(omittingEmptySubsequences: false, whereSeparator: separators.contains).map(String.init)[...]
                    ).reversed())
                }
                continue
            }
            if !pending.isEmpty {
                guard case .directory = entry else { throw pathError(candidate) }
            } else if case .other = entry {
                throw pathError(candidate)
            }
            resolved.append(component)
        }
        return ResolvedExportDestination(url: URL(fileURLWithPath: join(root, resolved), isDirectory: true))
    }

    private static func compact(_ parts: ArraySlice<String>) -> [String] {
        let named = parts.filter { !$0.isEmpty }
        return !named.isEmpty && parts.last?.isEmpty == true ? named + ["."] : named
    }

    #if os(Windows)
    private static let separators: Set<Character> = ["/", "\\"]
    private static func isRootSpecifier(_ path: String) -> Bool {
        guard let first = path.first, separators.contains(first) else { return false }
        return path.dropFirst().first.map { !separators.contains($0) } ?? true
    }
    private static func isAbsolute(_ path: String) -> Bool {
        drivePrefix(path) != nil || path.hasPrefix("\\\\") || path.hasPrefix("//")
    }
    private static func drivePrefix(_ path: String) -> String? {
        let chars = Array(path)
        guard chars.count >= 2, chars[1] == ":", chars[0].isASCII,
              ("A"..."Z").contains(String(chars[0]).uppercased()) else { return nil }
        return String(chars.prefix(2))
    }
    private static func parse(_ input: String, relativeRoot: String? = nil) throws -> (root: String, components: [String]) {
        let path = input.hasPrefix("\\??\\") ? "\\\\?\\" + input.dropFirst(4) : input
        let parts = path.split(omittingEmptySubsequences: false, whereSeparator: separators.contains).map(String.init)
        let leading = path.prefix(while: separators.contains).count
        if leading >= 2 {
            guard leading == 2, parts.count >= 4 else { throw winError(ERROR_BAD_PATHNAME, path) }
            let prefix = String(path.prefix(4))
            if parts[2] == "?" || parts[2] == "." {
                if parts[3].caseInsensitiveCompare("UNC") == .orderedSame {
                    guard parts.count >= 6, !parts[4].isEmpty, !parts[5].isEmpty else { throw winError(ERROR_BAD_PATHNAME, path) }
                    return (prefix + parts[3] + "\\" + parts[4] + "\\" + parts[5], compact(parts.dropFirst(6)))
                }
                if drivePrefix(parts[3]) != nil { return (prefix + parts[3] + "\\", compact(parts.dropFirst(4))) }
                return (prefix + parts[3], compact(parts.dropFirst(4)))
            }
            guard !parts[2].isEmpty, !parts[3].isEmpty else { throw winError(ERROR_BAD_PATHNAME, path) }
            return ("\\\\" + parts[2] + "\\" + parts[3], compact(parts.dropFirst(4)))
        }
        if let drive = drivePrefix(path) {
            if path.count > 2, path.dropFirst(2).first.map({ separators.contains($0) }) == true {
                return (drive + "\\", Array(parts.dropFirst(1)))
            }
            var buffer = [WCHAR](repeating: 0, count: 32_768)
            let length = drive.withCString(encodedAs: UTF16.self) { GetFullPathNameW($0, DWORD(buffer.count), &buffer, nil) }
            guard length != 0 else { throw winError(GetLastError(), path) }
            guard length < DWORD(buffer.count) else { throw winError(ERROR_FILENAME_EXCED_RANGE, path) }
            let base = try parse(String(decoding: buffer.prefix(Int(length)), as: UTF16.self))
            let rest = path.dropFirst(2).split(omittingEmptySubsequences: false, whereSeparator: separators.contains).map(String.init)
            return (base.root, base.components + compact(rest[...]))
        }
        let base = try parse(FileManager.default.currentDirectoryPath)
        if leading == 1 { return (relativeRoot ?? base.root, Array(parts.dropFirst(0))) }
        return (base.root, base.components + parts)
    }
    private static func join(_ root: String, _ components: [String]) -> String {
        guard !components.isEmpty else { return root }
        return root + (root.last.map { separators.contains($0) } == true ? "" : "\\") + components.joined(separator: "\\")
    }
    private static func typedEntry(_ path: String) throws -> Entry? {
        let attributes = path.withCString(encodedAs: UTF16.self) { GetFileAttributesW($0) }
        guard attributes != INVALID_FILE_ATTRIBUTES else {
            let code = GetLastError()
            if code == ERROR_FILE_NOT_FOUND || code == ERROR_PATH_NOT_FOUND { return nil }
            throw winError(code, path)
        }
        if attributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
            var data = WIN32_FIND_DATAW()
            let handle = path.withCString(encodedAs: UTF16.self) { FindFirstFileW($0, &data) }
            guard handle != INVALID_HANDLE_VALUE else { throw winError(GetLastError(), path) }
            FindClose(handle)
            if data.dwReserved0 == IO_REPARSE_TAG_SYMLINK || data.dwReserved0 == IO_REPARSE_TAG_MOUNT_POINT {
                return .link(try FileManager.default.destinationOfSymbolicLink(atPath: path))
            }
            return .other
        }
        return attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0 ? .directory : .regular
    }
    private static func winError<Code: BinaryInteger>(_ code: Code, _ path: String) -> NSError {
        NSError(domain: "NSWin32ErrorDomain", code: Int(code), userInfo: [NSFilePathErrorKey: path])
    }
    private static func pathError(_ path: String) -> NSError { winError(ERROR_DIRECTORY, path) }
    private static func emptyPathError() -> NSError { winError(ERROR_PATH_NOT_FOUND, "") }
    #else
    private static let separators: Set<Character> = ["/"]
    private static func isRootSpecifier(_ path: String) -> Bool { path.hasPrefix("/") }
    private static func isAbsolute(_ path: String) -> Bool { path.hasPrefix("/") }
    private static func parse(_ path: String, relativeRoot: String? = nil) throws -> (root: String, components: [String]) {
        let current = path.hasPrefix("/") ? [] : FileManager.default.currentDirectoryPath.split(separator: "/").map(String.init)
        return ("/", current + compact(path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)[...]))
    }
    private static func join(_ root: String, _ components: [String]) -> String {
        components.isEmpty ? root : root + components.joined(separator: "/")
    }
    private static func typedEntry(_ path: String) throws -> Entry? {
        var info = stat()
        let result = path.withCString { lstat($0, &info) }
        guard result == 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path])
        }
        let type = info.st_mode & mode_t(S_IFMT)
        if type == mode_t(S_IFLNK) { return .link(try FileManager.default.destinationOfSymbolicLink(atPath: path)) }
        if type == mode_t(S_IFDIR) { return .directory }
        if type == mode_t(S_IFREG) { return .regular }
        return .other
    }
    private static func pathError(_ path: String) -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR), userInfo: [NSFilePathErrorKey: path]) }
    private static func emptyPathError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT), userInfo: [NSFilePathErrorKey: ""]) }
    #endif
}
