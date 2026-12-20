#if os(Windows)
import Foundation
import WinSDK

/// Foundation cannot create directories below a long `\\?\` path, so fixtures create each level with Win32.
func createExtendedWindowsDirectory(_ path: String) throws {
    guard CreateDirectoryW(Array(path.utf16) + [0], nil) || GetLastError() == DWORD(ERROR_ALREADY_EXISTS) else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path, "Win32Error": GetLastError()])
    }
}
#endif
