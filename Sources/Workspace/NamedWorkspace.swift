// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import TextTankCore

/// File references and presentation state only. Never restore a recovery record or a session snapshot here.
struct NamedWorkspace: Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var session: LastSessionLayout
    var folders: [URL]
    var searches: [NamedFolderSearch]

    private static func checkPath(_ url: URL) throws {
        try WorkspaceStore.validateLocalURL(url)
        guard url.path.utf8.count <= 4096, url.user == nil, url.password == nil, url.port == nil,
            url.baseURL == nil, !url.pathComponents.contains(".")
        else { throw WorkspaceError.unsafeLocation }
    }

    func validate() throws {
        guard !name.isEmpty, name.utf8.count <= 256, name == name.trimmingCharacters(in: .whitespacesAndNewlines),
            name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        else { throw WorkspaceError.invalid("Enter a short, single-line workspace name.") }
        guard session.files.count <= 100, folders.count <= 100, searches.count <= 100 else {
            throw WorkspaceError.invalid("A workspace can keep up to 100 files, 100 folders and 100 saved searches.")
        }
        guard session.version == 1, session.untitled == nil, session.files.allSatisfy({ $0.kept == nil }) else {
            throw WorkspaceError.invalid("Named workspaces can only refer to saved files.")
        }
        // Use the session codec's full path, tab and reference checks, including IDs across cloned views.
        _ = try session.encoded()
        for file in session.files {
            let url = URL(fileURLWithPath: file.path, isDirectory: false)
            try Self.checkPath(url)
            guard url.path == file.path, url.pathExtension.lowercased() != WorkspaceStore.sessionFileExtension
            else { throw WorkspaceError.invalid("Choose a document instead of a session snapshot.") }
        }
        for folder in folders { try Self.checkPath(folder) }
        try WorkspaceBrowserState(folders: folders).validate()
        var library = NamedFolderSearchLibrary()
        library.searches = searches
        try library.validate()
        for folder in searches.compactMap({ $0.settings.folder }) { try Self.checkPath(folder) }
        let directories = Set((folders + searches.compactMap { $0.settings.folder }).map(\.path))
        guard directories.isDisjoint(with: session.files.map(\.path)) else {
            throw WorkspaceError.invalid("A workspace path cannot identify both a file and a folder.")
        }
        // Saved positions are requests, never unbounded inputs to editor or viewport arithmetic.
        let maximum = Int(Int32.max)
        for tab in session.layout.groups.flatMap(\.tabs) {
            var positions = [tab.anchorByte, tab.caretByte, tab.firstVisibleLine]
            if let split = tab.split {
                positions += [
                    split.otherAnchorByte, split.otherCaretByte, split.otherFirstVisibleLine,
                    split.otherHorizontalOffset, split.activeHorizontalOffset
                ]
                for case let .wrapped(line, subline)? in [split.activeWrapping, split.otherWrapping] {
                    positions += [line, subline]
                }
            }
            guard positions.allSatisfy({ (0...maximum).contains($0) }) else {
                throw WorkspaceError.invalid("The saved workspace includes an invalid viewing position.")
            }
        }
    }

    /// Locate changes references only. Match path components so relocating "Notes" never redirects "Notes Old".
    mutating func relocate(_ old: URL, to new: URL) throws {
        try validate()
        try Self.checkPath(old)
        try Self.checkPath(new)
        let directory =
            folders.contains { $0.path == old.path } || searches.contains { $0.settings.folder?.path == old.path }
        guard directory || session.files.contains(where: { $0.path == old.path }) else {
            throw WorkspaceError.invalid("That location is no longer in this workspace. Choose another entry.")
        }
        let prefix = old.pathComponents
        func moved(_ url: URL, isDirectory: Bool) -> URL {
            if url.path == old.path { return new }
            guard directory, url.pathComponents.starts(with: prefix) else { return url }
            let suffix = url.pathComponents.dropFirst(prefix.count).joined(separator: "/")
            return new.appendingPathComponent(suffix, isDirectory: isDirectory)
        }
        var updated = self
        let files = try session.files.map { file in
            let original = URL(fileURLWithPath: file.path, isDirectory: false)
            return try LastSessionLayout.File(
                id: file.id, url: moved(original, isDirectory: false), encoding: file.encoding)
        }
        updated.session = try LastSessionLayout(files: files, layout: session.layout)
        updated.folders = folders.map { moved($0, isDirectory: true) }
        updated.searches = searches.map { search in
            var settings = search.settings
            settings.folder = settings.folder.map { moved($0, isDirectory: true) }
            return NamedFolderSearch(id: search.id, name: search.name, settings: settings)
        }
        try updated.validate()
        self = updated
    }
}

struct NamedWorkspaceStore: Sendable {
    private struct Library: VersionedLibrary {
        var version = 1
        var entries: [NamedWorkspace]
        static let maximumBytes = SizePolicy.standard.workspaceLayout
        static let libraryContext = "Named Workspaces"
        static var librarySizeError: Error {
            WorkspaceError.invalid("The named workspaces exceed the storage limit. Keep fewer files or searches.")
        }
        func validate() throws {
            guard version == 1, entries.count <= 100, Set(entries.map(\.id)).count == entries.count else {
                throw WorkspaceError.invalid("The workspace library is unsupported or exceeds 100 workspaces.")
            }
            for entry in entries { try entry.validate() }
            guard Set(entries.map { $0.name.lowercased() }).count == entries.count else {
                throw WorkspaceError.invalid("A workspace already has this name. Choose another name.")
            }
        }
    }

    let url: URL

    init(url: URL = AppStorage.url(.namedWorkspaces)) {
        self.url = url
    }

    private func bytes() throws -> Data? {
        do { return try PrivateFileStore.read(url, maximumBytes: Library.maximumBytes) } catch
            where error.isFileNotFound
        { return nil }
    }

    func read() throws -> [NamedWorkspace] {
        guard let data = try bytes() else { return [] }
        return try Library.decode(data).entries
    }

    func save(_ entries: [NamedWorkspace], replacing expected: [NamedWorkspace]) throws {
        let data = try Library(entries: entries).encoded()
        let prior = try Library(entries: expected).encoded()
        try PrivateFileStore.prepareDirectory(url.deletingLastPathComponent())
        let directory = try PrivateFileStore.directoryDescriptor(for: url)
        defer { close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else {
            throw FileOperationFailure(errno, operation: "lock named workspaces", path: url.path)
        }
        // Compare bytes rather than Swift equality, which treats distinct Unicode spellings as equal.
        // Unknown fields or an unreadable file must never be silently dropped by an older writer.
        let current = try bytes()
        let changed = WorkspaceError.invalid("The workspace library changed. Reopen Named Workspaces and try again.")
        guard current.map({ $0 == prior }) ?? expected.isEmpty else { throw changed }
        try PrivateFileStore.write(
            data, to: url, maximumBytes: Library.maximumBytes,
            beforeCommit: { guard try bytes() == current else { throw changed } }, requireMissing: current == nil)
    }
}
