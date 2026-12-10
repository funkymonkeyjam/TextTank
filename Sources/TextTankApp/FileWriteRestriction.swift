// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

/// Disk state is independent of the shared Scintilla Read Only setting. Query fresh metadata
/// for a known regular file without opening its contents or clearing any restriction.
enum FileWriteRestriction: LocalizedError, Equatable, Sendable {
    case finderLock, protectedFlags, readOnlyVolume, permissions, folderPermissions

    var label: String {
        switch self {
        case .finderLock: "Locked in Finder"
        case .protectedFlags: "Protected by file flags"
        case .readOnlyVolume: "Read-only volume"
        case .permissions: "Write access denied"
        case .folderPermissions: "Folder write access denied"
        }
    }

    var errorDescription: String? {
        switch self {
        case .finderLock: "The file is locked in Finder."
        case .protectedFlags: "File protection flags prevent replacing this file."
        case .readOnlyVolume: "The file is on a read-only volume."
        case .permissions: "You don’t have permission to write to the file."
        case .folderPermissions: "You don’t have permission to save a file in this folder."
        }
    }

    var recoverySuggestion: String? {
        "Use Save As to save your text in a writable location."
    }

    static func inspect(_ url: URL) throws -> Self? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        if info.st_flags & UInt32(SF_IMMUTABLE | SF_APPEND | UF_APPEND) != 0 { return .protectedFlags }
        if info.st_flags & UInt32(UF_IMMUTABLE) != 0 { return .finderLock }

        var volume = statfs()
        guard statfs(url.path, &volume) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if volume.f_flags & UInt32(MNT_RDONLY) != 0 { return .readOnlyVolume }
        if let restriction = try deniedAccess(url, mode: W_OK, reason: .permissions) { return restriction }
        return try deniedAccess(url.deletingLastPathComponent(), mode: W_OK | X_OK, reason: .folderPermissions)
    }

    private static func deniedAccess(_ url: URL, mode: Int32, reason: Self) throws -> Self? {
        guard access(url.path, mode) == 0 else {
            switch errno {
            case EROFS: return .readOnlyVolume
            case EACCES, EPERM: return reason
            case ENOENT: return nil
            default: throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return nil
    }
}
