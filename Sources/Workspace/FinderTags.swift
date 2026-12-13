// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

/// Finder owns tag names and colors. Only the reviewed file's membership changes.
/// Keep reads fresh and off the main thread, even when a local provider is slow.
package enum FinderTags {
    package struct Snapshot: Sendable {
        fileprivate let url: URL
        fileprivate let identity: FileSignature
        package let names: [String]
    }

    enum Failure: LocalizedError {
        case changed, unavailable, restricted, invalid, uncertain
        var errorDescription: String? {
            switch self {
            case .changed:
                return Strings.text("tags.changed", "The file or its tags changed. Reopen Finder Tags to review them.")
            case .unavailable:
                return Strings.text("tags.unavailable", "Check that the file is downloaded and accessible on this Mac.")
            case .restricted:
                return Strings.text(
                    "tags.restricted",
                    "Check the file’s lock and permissions in Finder. Files with multiple hard links can’t be tagged here."
                )
            case .invalid:
                return Strings.text("tags.invalid", "Check the tag names in Finder before editing them here.")
            case .uncertain:
                return Strings.text(
                    "tags.uncertain",
                    "The tag change could not be verified. Check the file in Finder before trying again.")
            }
        }
    }

    package static func matches(_ name: String, in tags: [String]) -> Bool {
        tags.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    package static func valid(_ names: [String]) -> Bool {
        guard names.count <= 64 else { return false }
        var seen = Set<String>()
        for name in names {
            guard !name.isEmpty, name.utf8.count <= 255,
                name.unicodeScalars.contains(where: {
                    !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
                }),
                name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                name.rangeOfCharacter(
                    from: CharacterSet.controlCharacters.union(.newlines).subtracting(
                        CharacterSet(charactersIn: "\u{200C}\u{200D}"))) == nil,
                seen.insert(name.folding(options: .caseInsensitive, locale: nil)).inserted
            else { return false }
        }
        return true
    }

    static func namesOnDisk(_ url: URL) throws -> [String] {
        var fresh = URL(fileURLWithPath: url.path, isDirectory: false)
        fresh.removeAllCachedResourceValues()
        return try fresh.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
    }

    package static func read(_ url: URL) throws -> [String] {
        try inspect(url).names
    }

    package static func capture(_ url: URL, expected: FileSignature) throws -> Snapshot {
        let snapshot = try inspect(url)
        guard sameFile(snapshot.identity, expected) else { throw Failure.changed }
        guard valid(snapshot.names) else { throw Failure.invalid }
        return snapshot
    }

    /// AppKit presentation and previous tag changes can advance ctime alone. Require
    /// the full signature, including ctime, again between review and commit.
    private static func sameFile(_ a: FileSignature, _ b: FileSignature) -> Bool {
        a.device == b.device && a.inode == b.inode && a.size == b.size
            && a.modifiedSeconds == b.modifiedSeconds && a.modifiedNanoseconds == b.modifiedNanoseconds
    }

    private static func inspect(_ url: URL, writing: Bool = false) throws -> Snapshot {
        try WorkspaceStore.validateLocalURL(url)
        return try FileResidency.withoutDownloads {
            let path = FileResidency.noFollowPath(url.path)
            let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { throw Failure.unavailable }
            defer { close(fd) }
            var info = stat(), volume = statfs()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0
            else { throw Failure.unavailable }
            guard info.st_flags & UInt32(SF_DATALESS) == 0 else { throw FileResidency.Failure.onlineOnly }
            if writing {
                guard info.st_nlink == 1, info.st_mode & 0o222 != 0,
                    info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) == 0, access(path, W_OK) == 0
                else { throw Failure.restricted }
            }
            let fresh = URL(fileURLWithPath: url.path, isDirectory: false)
            let values = try fresh.resourceValues(forKeys: [
                .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
            ])
            try FileResidency.check(
                flags: info.st_flags, ubiquitous: values.isUbiquitousItem == true,
                download: values.ubiquitousItemDownloadingStatus)
            // A combined tag and ubiquity request can return nil for a newly tagged file.
            let names = try namesOnDisk(url)
            var after = stat()
            guard lstat(path, &after) == 0, FileSignature(after) == FileSignature(info) else { throw Failure.changed }
            return Snapshot(url: fresh, identity: FileSignature(info), names: names)
        }
    }

    /// Cancellation wins up to the start of the metadata write. Never report cancellation
    /// after committing and never retry an uncertain result.
    package final class Write: @unchecked Sendable {
        fileprivate let coordinator = NSFileCoordinator()
        private let lock = NSLock()
        private var cancelled = false
        private var committing = false
        package init() {}
        @discardableResult package func cancel() -> Bool {
            let accepted = lock.withLock {
                guard !committing else { return false }
                cancelled = true
                return true
            }
            if accepted { coordinator.cancel() }
            return accepted
        }
        fileprivate func begin() throws {
            try lock.withLock {
                guard !cancelled, !committing else { throw CancellationError() }
                committing = true
            }
        }
    }

    package static func apply(_ names: [String], to snapshot: Snapshot, write: Write = Write()) throws {
        guard valid(names) else { throw Failure.invalid }
        var error: NSError?
        var result: Result<Void, Error>?
        write.coordinator.coordinate(
            writingItemAt: snapshot.url, options: .contentIndependentMetadataOnly, error: &error
        ) {
            url in
            result = Result {
                guard url.path.utf8.elementsEqual(snapshot.url.path.utf8) else { throw Failure.changed }
                try FileResidency.withoutDownloads {
                    let current = try inspect(url, writing: true)
                    guard current.identity == snapshot.identity,
                        current.names.map({ Data($0.utf8) }) == snapshot.names.map({ Data($0.utf8) })
                    else { throw Failure.changed }
                    if names.elementsEqual(current.names, by: { $0.utf8.elementsEqual($1.utf8) }) { return }
                    var target = URL(fileURLWithPath: url.path, isDirectory: false)
                    var changes = URLResourceValues()
                    changes.tagNames = names
                    try write.begin()
                    do {
                        try target.setResourceValues(changes)
                        let confirmed = try inspect(url)
                        guard sameFile(confirmed.identity, current.identity),
                            confirmed.names.count == names.count,
                            Set(confirmed.names.map { Data($0.utf8) }) == Set(names.map { Data($0.utf8) })
                        else { throw Failure.uncertain }
                    } catch { throw Failure.uncertain }
                }
            }
        }
        if let result { return try result.get() }
        if let error { throw error }
        throw Failure.unavailable
    }
}
