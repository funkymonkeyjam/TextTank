// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

/// Apple TN3150. A metadata check alone cannot protect intermediate directories or
/// prevent eviction between inspection and read. Keep this scope synchronous so
/// the original thread policy is restored before a task can suspend.
package enum FileResidency {
    // Foundation standardization can remove /private for the system aliases.
    // Expand only those system aliases before opening with O_NOFOLLOW_ANY.
    package static func noFollowPath(_ path: String) -> String {
        for root in ["/var", "/tmp", "/etc"] where path == root || path.hasPrefix(root + "/") {
            return "/private" + path
        }
        return path
    }

    package enum Failure: LocalizedError {
        case onlineOnly, unknown, policy
        package var errorDescription: String? {
            switch self {
            case .onlineOnly: return "Download this item in Finder, then try again."
            case .unknown: return "Check that this item is downloaded in Finder, then try again."
            case .policy: return "TextTank couldn’t prevent automatic downloads. Try again later."
            }
        }
    }

    package static func withoutDownloads<T>(_ work: () throws -> T) throws -> T {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(type, scope)
        guard previous >= 0 else { throw Failure.policy }
        let change = previous != IOPOL_MATERIALIZE_DATALESS_FILES_OFF
        if change && setiopolicy_np(type, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) != 0 {
            throw Failure.policy
        }
        defer { if change { _ = setiopolicy_np(type, scope, previous) } }
        do { return try work() } catch  where blocked(error) { throw Failure.onlineOnly }
    }

    package static func blocked(_ error: Error) -> Bool {
        if case Failure.onlineOnly = error { return true }
        if let operation = error as? FileOperationFailure { return operation.errorNumber == EDEADLK }
        let failure = error as NSError
        if failure.domain == NSPOSIXErrorDomain { return failure.code == Int(EDEADLK) }
        guard let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
        return cause.domain == NSPOSIXErrorDomain && cause.code == Int(EDEADLK)
    }

    package static func check(flags: UInt32, ubiquitous: Bool, download: URLUbiquitousItemDownloadingStatus?) throws {
        if flags & UInt32(SF_DATALESS) != 0 || download == .notDownloaded { throw Failure.onlineOnly }
        if ubiquitous && download != .current && download != .downloaded { throw Failure.unknown }
    }

    /// Use within withoutDownloads. No provider paths, sizes or filename suffixes
    /// identify placeholders. Leave missing, special and symbolic files to the
    /// caller’s existing descriptor and path checks, preserving their diagnostics.
    private static func inspect(_ url: URL) throws -> stat? {
        var info = stat()
        guard url.isFileURL, !url.path.utf8.contains(0) else { throw Failure.unknown }
        guard lstat(url.path, &info) == 0 else {
            if errno == EDEADLK { throw Failure.onlineOnly }
            return nil
        }
        if info.st_flags & UInt32(SF_DATALESS) != 0 { throw Failure.onlineOnly }
        return info
    }

    /// Bulk reads also check SF_DATALESS on their opened descriptor before sampling
    /// and keep materialization off throughout. Avoid a second URL metadata query
    /// per enumerated item on that path.
    package static func requireOnDisk(_ url: URL) throws {
        _ = try inspect(url)
    }

    package static func requireLocal(_ url: URL) throws {
        guard let info = try inspect(url), info.st_mode & S_IFMT == S_IFREG else { return }
        let fresh = URL(fileURLWithPath: url.path, isDirectory: false)
        let values = try fresh.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        try check(
            flags: info.st_flags, ubiquitous: values.isUbiquitousItem == true,
            download: values.ubiquitousItemDownloadingStatus)
    }
}
