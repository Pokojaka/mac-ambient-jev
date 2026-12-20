#if os(Windows)
import Foundation
import WinSDK

/// Foundation cannot create directories below a long `\\?\` path, so fixtures create each level with Win32.
func createExtendedWindowsDirectory(_ path: String) throws {
    guard CreateDirectoryW(Array(path.utf16) + [0], nil) || GetLastError() == DWORD(ERROR_ALREADY_EXISTS) else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path, "Win32Error": GetLastError()])
    }
}

func createWindowsDirectorySymlink(_ path: String, target: String) throws {
    guard CreateSymbolicLinkW(Array(path.utf16) + [0], Array(target.utf16) + [0], 3) != 0 else {
        throw CocoaError(.fileWriteUnknown, userInfo: ["Win32Error": GetLastError()])
    }
}
#endif
