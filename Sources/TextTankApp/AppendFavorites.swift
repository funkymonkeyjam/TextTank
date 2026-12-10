// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

struct AppendFavorite: Equatable, Codable {
    let path: String
    let device: Int64
    let inode: UInt64
    let createdSeconds: Int
    let createdNanoseconds: Int

    var url: URL { URL(fileURLWithPath: path) }

    init(at url: URL) throws {
        let opened = try PrivateFileStore.openRegularFile(url, maximumBytes: Int.max)
        defer { close(opened.descriptor) }
        path = url.path
        device = Int64(opened.info.st_dev)
        inode = UInt64(opened.info.st_ino)
        createdSeconds = opened.info.st_birthtimespec.tv_sec
        createdNanoseconds = opened.info.st_birthtimespec.tv_nsec
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path.utf8.elementsEqual(rhs.path.utf8) && lhs.device == rhs.device && lhs.inode == rhs.inode
            && lhs.createdSeconds == rhs.createdSeconds && lhs.createdNanoseconds == rhs.createdNanoseconds
    }

    func validate() throws {
        guard let current = try? AppendFavorite(at: url), self == current else {
            throw WorkspaceError.invalid("The favorite file moved or was replaced. Choose the file again.")
        }
    }

    func refersTo(_ signature: FileSignature?) -> Bool {
        signature?.device == device && signature?.inode == inode
    }
}

/// Paths and filesystem identities only. All writers compare the exact private library under a
/// directory lock. A stale favorite is harmless until the person explicitly chooses its file again.
@MainActor final class AppendFavorites {
    static let shared = AppendFavorites()
    static let limit = 8
    private struct Library: VersionedLibrary {
        var version = 1
        var entries: [AppendFavorite]
        static let maximumBytes = 64 * 1024
        static let libraryContext = "Append Favorites"
        static var librarySizeError: Error { WorkspaceError.invalid("The favorites list is too large.") }
        func validate() throws {
            guard version == 1, entries.count <= 8,
                Set(entries.map { Data($0.path.utf8) }).count == entries.count,
                entries.allSatisfy({ $0.path.hasPrefix("/") && !$0.path.utf8.contains(0) && $0.inode > 0 })
            else { throw WorkspaceError.invalid("The saved favorites list could not be read.") }
        }
    }

    // Ordinary saves need no repeated storage I/O in an installation with no pinned files.
    private var cachedPaths: Set<String>?
    private var cachedStore: URL?
    private var cachedIdentity: FileSignature?
    private var libraryIdentity: FileSignature? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return FileSignature(info)
    }
    private var url: URL { AppStorage.url(.appendFavorites) }

    private func bytes() throws -> Data? {
        do { return try PrivateFileStore.read(url, maximumBytes: Library.maximumBytes) } catch
            where error.isFileNotFound
        { return nil }
    }

    private func cache(_ entries: [AppendFavorite]) {
        cachedPaths = Set(entries.map(\.path))
        cachedStore = url
        cachedIdentity = libraryIdentity
    }

    func entries() throws -> [AppendFavorite] {
        let entries = try bytes().map { try Library.decode($0).entries } ?? []
        cache(entries)
        return entries
    }

    private func change(_ mutate: (inout [AppendFavorite]) throws -> Void) throws {
        try PrivateFileStore.prepareDirectory(url.deletingLastPathComponent())
        let directory = try PrivateFileStore.directoryDescriptor(for: url)
        defer { close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw FormFailure.busy }
        let prior = try bytes()
        let library = try prior.map { try Library.decode($0) } ?? Library(entries: [])
        guard try prior == nil || library.encoded() == prior else { throw FormFailure.changed }
        var entries = library.entries
        try mutate(&entries)
        if entries != library.entries {
            try PrivateFileStore.write(
                try Library(entries: entries).encoded(), to: url, maximumBytes: Library.maximumBytes,
                beforeCommit: { guard try self.bytes() == prior else { throw FormFailure.changed } },
                requireMissing: prior == nil)
        }
        cache(entries)
    }

    func keep(_ favorite: AppendFavorite) throws {
        try favorite.validate()
        try change { entries in
            entries.removeAll { $0.path.utf8.elementsEqual(favorite.path.utf8) }
            guard entries.count < Self.limit else {
                throw WorkspaceError.invalid("Remove a favorite before keeping another file.")
            }
            entries.append(favorite)
        }
    }

    func remove(_ favorite: AppendFavorite) throws {
        try change { entries in
            guard let index = entries.firstIndex(of: favorite) else { throw FormFailure.changed }
            entries.remove(at: index)
        }
    }

    func validate(_ favorite: AppendFavorite) throws {
        guard try entries().contains(favorite) else { throw FormFailure.changed }
        try favorite.validate()
    }

    func favoriteBeforeSaving(_ destination: URL) -> AppendFavorite? {
        if cachedStore == url, let cachedPaths, !cachedPaths.contains(destination.path),
            cachedIdentity == libraryIdentity
        {
            return nil
        }
        guard let favorite = try? entries().first(where: { $0.path.utf8.elementsEqual(destination.path.utf8) }),
            (try? favorite.validate()) != nil
        else { return nil }
        return favorite
    }

    func didSave(_ favorite: AppendFavorite, staged: FileSignature?) {
        // Only follow the actual inode just written by this NSDocument. A path or content
        // digest by itself would accept an unrelated replacement with identical bytes.
        guard let updated = try? AppendFavorite(at: favorite.url), updated.refersTo(staged) else { return }
        try? change { entries in
            guard let index = entries.firstIndex(of: favorite) else { return }
            entries[index] = updated
        }
    }
}
