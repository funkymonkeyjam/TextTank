// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import TextTankCore
import os

struct CollectionMember: Equatable, Sendable {
    let url: URL
    let identity: FileSignature

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity && lhs.url.path.utf8.elementsEqual(rhs.url.path.utf8)
    }
}

struct CollectionSnapshot: Sendable {
    let members: [CollectionMember]
    let omitted: Int
    let limited: Bool
}

/// Persist only the user's criteria and the identity of one chosen workspace folder.
struct SmartCollection: Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    let root: URL
    let identity: WorkspaceLocationIdentity
    let fileExtension: String?
    let filters: FileFilters

    func validate() throws {
        func literal(_ text: String, maximum: Int) -> Bool {
            let forbidden = CharacterSet.controlCharacters.union(.newlines).subtracting(
                CharacterSet(charactersIn: "\u{200C}\u{200D}"))
            return !text.isEmpty && text.utf8.count <= maximum
                && text == text.trimmingCharacters(in: .whitespacesAndNewlines)
                && text.rangeOfCharacter(from: forbidden) == nil
                && text.unicodeScalars.contains {
                    !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
                }
        }
        guard literal(name, maximum: 256) else {
            throw WorkspaceError.invalid(
                Strings.text("collection.invalidName", "Enter a short, single-line collection name."))
        }
        if let fileExtension {
            guard literal(fileExtension, maximum: 255), !fileExtension.utf8.contains(46),
                !fileExtension.utf8.contains(47)
            else {
                throw WorkspaceError.invalid(
                    Strings.text("collection.invalidExtension", "Enter a single file extension without a dot or slash.")
                )
            }
        }
        try WorkspaceStore.validateLocalURL(root)
        guard root.path.utf8.count <= 4096, root.baseURL == nil, root.user == nil, root.password == nil,
            root.port == nil, !root.pathComponents.contains("."), identity.inode > 0,
            (0..<1_000_000_000).contains(identity.createdNanoseconds)
        else { throw WorkspaceError.unsafeLocation }
        try filters.validate()
        guard filters.folder == nil, filters.language == nil, filters.open == nil else {
            throw WorkspaceError.invalid(
                Strings.text("collection.unsupportedFilters", "This collection uses unsupported filters."))
        }
    }

    fileprivate static var stale: WorkspaceError {
        .invalid(Strings.text("collection.staleItem", "The file or its location changed. Refresh the collection."))
    }

    fileprivate func acceptsType(_ url: URL) -> Bool {
        guard let fileExtension else { return true }
        return url.pathExtension.caseInsensitiveCompare(fileExtension) == .orderedSame
    }

    /// A delayed provider cannot occupy the observer or the open command indefinitely.
    private static let probes = FileProbePool(width: 1, ceiling: 2, reserve: 0, cooldown: 1)

    fileprivate static var timeout: WorkspaceError {
        .invalid(Strings.text("collection.timeout", "The folder did not respond in time. Try refreshing later."))
    }

    private func bounded(_ work: @escaping @Sendable () throws -> Void) throws {
        try Task.checkCancellation()
        let result = Self.probes.value(for: root, within: 2) { _ in Result { try work() } }
        try Task.checkCancellation()
        guard let result else { throw Self.timeout }
        try result.get()
    }

    func verifyRoot() throws {
        try bounded { try inspectRoot() }
    }

    fileprivate func inspectRoot() throws {
        try validate()
        try Task.checkCancellation()
        try FileResidency.withoutDownloads {
            guard try WorkspaceLocationIdentity.inspect(root, directory: true) == identity,
                try CollectionInventory.visible(root, directory: true)
            else {
                throw WorkspaceError.invalid(
                    Strings.text("collection.staleRoot", "The workspace folder changed. Choose the folder again."))
            }
        }
    }

    /// Recheck every ancestor and the reviewed row, including mutable tag/date criteria, before opening.
    func verify(_ item: CollectionMember) throws {
        try bounded { try inspectMember(item) }
    }

    private func inspectMember(_ item: CollectionMember) throws {
        try FileResidency.withoutDownloads {
            try inspectRoot()
            let prefix = root.path == "/" ? "/" : root.path + "/"
            try WorkspaceStore.validateLocalURL(item.url)
            guard let parts = FolderSearch.relativeComponents(of: item.url.path, under: prefix),
                parts.count <= CollectionInventory.maximumDirectories, acceptsType(item.url)
            else { throw Self.stale }
            var current = root
            for part in parts.dropLast() {
                try Task.checkCancellation()
                current.appendPathComponent(part, isDirectory: true)
                _ = try WorkspaceLocationIdentity.metadata(current, directory: true)
                guard try CollectionInventory.visible(current, directory: true) else { throw Self.stale }
            }
            guard try CollectionInventory.member(item.url, definition: self, expected: item.identity) == item else {
                throw Self.stale
            }
            try inspectRoot()
        }
    }
}

struct SmartCollectionStore: Sendable {
    private struct Library: VersionedLibrary {
        var version = 1
        let entries: [SmartCollection]
        static let maximumBytes = SizePolicy.standard.workspacePreferences
        static let libraryContext = "Smart Collections"
        static var librarySizeError: Error {
            WorkspaceError.invalid(
                Strings.text("collection.tooLarge", "The collection library exceeds the storage limit."))
        }
        func validate() throws {
            guard version == 1, entries.count <= 100, Set(entries.map(\.id)).count == entries.count else {
                throw WorkspaceError.invalid(
                    Strings.text("collection.libraryInvalid", "The library is unsupported or exceeds 100 collections."))
            }
            for entry in entries { try entry.validate() }
            guard Set(entries.map { $0.name.folding(options: .caseInsensitive, locale: nil) }).count == entries.count
            else {
                throw WorkspaceError.invalid(
                    Strings.text("collection.duplicateName", "A collection already has this name. Choose another name.")
                )
            }
        }
    }

    let url: URL
    init(url: URL = AppStorage.url(.smartCollections)) { self.url = url }

    private func bytes() throws -> Data? {
        do { return try PrivateFileStore.read(url, maximumBytes: Library.maximumBytes) } catch
            where error.isFileNotFound
        { return nil }
    }

    func read() throws -> [SmartCollection] {
        guard let data = try bytes() else { return [] }
        let library = try Library.decode(data)
        guard try Library.hasSameFields(data, as: library.encoded()) else {
            throw WorkspaceError.invalid(
                Strings.text("collection.unknownFields", "This collection library uses unsupported fields."))
        }
        return library.entries
    }

    func save(_ entries: [SmartCollection], replacing expected: [SmartCollection]) throws {
        let data = try Library(entries: entries).encoded()
        let prior = try Library(entries: expected).encoded()
        // A normalization-only edit still needs a fresh root check. Unchanged definitions
        // may stay unavailable when another definition is edited or removed.
        let byID = Dictionary(uniqueKeysWithValues: expected.map { ($0.id, $0) })
        let modified = try entries.filter { entry in
            guard let existing = byID[entry.id] else { return true }
            return try SavedConfiguration.bytes(entry) != SavedConfiguration.bytes(existing)
        }
        for entry in modified { try entry.verifyRoot() }
        try PrivateFileStore.prepareDirectory(url.deletingLastPathComponent())
        let directory = try PrivateFileStore.directoryDescriptor(for: url)
        defer { close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else {
            throw FileOperationFailure(errno, operation: "lock smart collections", path: url.path)
        }
        let current = try bytes()
        let changed = WorkspaceError.invalid(
            Strings.text("collection.libraryChanged", "The collection library changed. Reopen Smart Collections."))
        guard try current.map({ try Library.hasSameFields($0, as: prior) }) ?? expected.isEmpty else { throw changed }
        try PrivateFileStore.write(
            data, to: url, maximumBytes: Library.maximumBytes,
            beforeCommit: {
                for entry in modified { try entry.verifyRoot() }
                try Task.checkCancellation()
                guard try bytes() == current else { throw changed }
            }, requireMissing: current == nil)
    }
}

/// DS-97, DS-100. Stream one entry at a time. A stalled provider may hold one worker but cannot
/// accumulate new workers on refresh or publish a late answer. No contents are sampled or decoded.
enum CollectionInventory {
    static let maximumDirectories = 512
    private static let slot = DispatchSemaphore(value: 1)

    static func scan(_ definition: SmartCollection) throws -> CollectionSnapshot {
        try scan(definition, deadline: ProcessInfo.processInfo.systemUptime + 5)
    }

    static func scan(
        _ definition: SmartCollection, deadline: TimeInterval, maximumEntries: Int = 20_000,
        maximumMembers: Int = 5_000, maximumFolders: Int = maximumDirectories,
        requireResident: @escaping @Sendable (URL) throws -> Void = { try FileResidency.requireOnDisk($0) }
    ) throws -> CollectionSnapshot {
        try Task.checkCancellation()
        try definition.validate()
        let timeout = SmartCollection.timeout
        guard slot.wait(timeout: .now() + 0.15) == .success else { throw timeout }
        let stop = Progress(totalUnitCount: 1)
        let answer = OSAllocatedUnfairLock<Result<CollectionSnapshot, Error>?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                slot.signal()
                done.signal()
            }
            let value = Result {
                try FileResidency.withoutDownloads {
                    var walk = Walk(
                        definition: definition, stop: stop, deadline: deadline, maximumEntries: maximumEntries,
                        maximumMembers: maximumMembers, maximumFolders: maximumFolders, requireResident: requireResident
                    )
                    return try walk.run()
                }
            }
            answer.withLock { $0 = value }
        }
        defer { stop.cancel() }
        while done.wait(timeout: .now() + 0.025) == .timedOut {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline + 0.5 else { throw timeout }
        }
        try Task.checkCancellation()
        guard let result = answer.withLock({ $0 }) else { throw timeout }
        return try result.get()
    }

    private static let privatePath = FileResidency.noFollowPath(AppStorage.url(.folderReplacements).path)
        .folding(options: .caseInsensitive, locale: nil)

    fileprivate static func visible(_ url: URL, directory: Bool) throws -> Bool {
        let name = url.lastPathComponent
        guard name.utf8.first != 46, !FolderSearch.isRecoveryArtifact(name) else { return false }
        if directory {
            let path = FileResidency.noFollowPath(url.path).folding(options: .caseInsensitive, locale: nil)
            guard path != privatePath, !path.utf8.starts(with: (privatePath + "/").utf8) else { return false }
        }
        let fresh = URL(fileURLWithPath: url.path, isDirectory: directory)
        let values = try fresh.resourceValues(forKeys: [.isHiddenKey, .isPackageKey])
        return values.isHidden != true && values.isPackage != true
    }

    fileprivate static func member(
        _ file: URL, definition: SmartCollection, expected: FileSignature
    ) throws -> CollectionMember? {
        let before = try WorkspaceLocationIdentity.metadata(file, directory: false)
        guard FileSignature(before) == expected else { throw SmartCollection.stale }
        guard try visible(file, directory: false),
            try definition.filters.matches(file, under: definition.root)
        else { return nil }
        try FileResidency.requireLocal(file)
        let after = try WorkspaceLocationIdentity.metadata(file, directory: false)
        guard FileSignature(after) == expected else { throw SmartCollection.stale }
        return CollectionMember(url: file, identity: expected)
    }

    private struct Walk {
        let definition: SmartCollection
        let stop: Progress
        let deadline: TimeInterval
        let maximumEntries: Int
        let maximumMembers: Int
        let maximumFolders: Int
        let requireResident: @Sendable (URL) throws -> Void
        var pending = [(URL, WorkspaceLocationIdentity)]()
        var members = [CollectionMember]()
        var visited = 0, omitted = 0
        var limited = false

        mutating func run() throws -> CollectionSnapshot {
            try definition.inspectRoot()
            pending.append((definition.root, definition.identity))
            var offset = 0
            while offset < pending.count {
                guard try canContinue(), offset < maximumFolders else {
                    limited = true
                    break
                }
                let (folder, expected) = pending[offset]
                do { try list(folder, expected: expected) } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if offset == 0 { throw error }
                    omitted += 1
                }
                offset += 1
                if visited > maximumEntries || members.count >= maximumMembers { break }
            }
            try definition.inspectRoot()
            members.sort { $0.url.path.utf8.lexicographicallyPrecedes($1.url.path.utf8) }
            return CollectionSnapshot(members: members, omitted: omitted, limited: limited)
        }

        mutating func canContinue() throws -> Bool {
            if stop.isCancelled { throw CancellationError() }
            if ProcessInfo.processInfo.systemUptime >= deadline || members.count >= maximumMembers {
                limited = true
                return false
            }
            return true
        }

        mutating func list(_ folder: URL, expected: WorkspaceLocationIdentity) throws {
            let fd = open(
                FileResidency.noFollowPath(folder.path),
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { throw WorkspaceError.unsafeLocation }
            var info = stat(), volume = statfs()
            guard fstat(fd, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0,
                Self.identity(info) == expected, fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
                let directory = fdopendir(fd)
            else {
                close(fd)
                throw WorkspaceError.unsafeLocation
            }
            defer { closedir(directory) }
            while try canContinue() {
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { omitted += 1 }
                    return
                }
                let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                    pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                        String(validatingCString: $0)
                    }
                }
                if name == "." || name == ".." { continue }
                visited += 1
                guard visited <= maximumEntries else {
                    limited = true
                    return
                }
                guard let name else {
                    omitted += 1
                    continue
                }
                if name.utf8.first == 46 || FolderSearch.isRecoveryArtifact(name) { continue }
                do {
                    try autoreleasepool { try inspect(name, in: folder, descriptor: fd) }
                } catch is CancellationError { throw CancellationError() } catch { omitted += 1 }
            }
        }

        private static func identity(_ info: stat) -> WorkspaceLocationIdentity {
            .init(
                device: Int64(info.st_dev), inode: info.st_ino, createdSeconds: info.st_birthtimespec.tv_sec,
                createdNanoseconds: info.st_birthtimespec.tv_nsec)
        }

        mutating func inspect(_ name: String, in folder: URL, descriptor: Int32) throws {
            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw SmartCollection.stale }
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFDIR || kind == S_IFREG, info.st_flags & UInt32(UF_HIDDEN) == 0 else { return }
            let file = folder.appendingPathComponent(name, isDirectory: kind == S_IFDIR)
            if kind == S_IFREG && !definition.acceptsType(file) { return }
            guard info.st_flags & UInt32(SF_DATALESS) == 0 else { throw FileResidency.Failure.onlineOnly }
            try requireResident(file)
            if kind == S_IFDIR {
                guard try CollectionInventory.visible(file, directory: true) else { return }
                guard pending.count < maximumFolders else {
                    limited = true
                    return
                }
                pending.append((file, Self.identity(info)))
            } else if let item = try CollectionInventory.member(
                file, definition: definition, expected: FileSignature(info))
            {
                members.append(item)
            }
        }
    }
}
