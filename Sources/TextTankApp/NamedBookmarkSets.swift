// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import EditorBridge
import TextTankCore

struct NamedLineBookmark: Codable, Equatable, Sendable {
    var id = UUID()
    var label: String
    var note: String?
    var path: String
    var line: Int
    var encoding: FileEncoding
    var version: String

    static let stale = WorkspaceError.invalid(
        Strings.text(
            "bookmarks.sets.stale",
            "The saved bookmark location has changed. Open the intended file, choose its line, then use Locate Here."))
    static let needsSource = WorkspaceError.invalid(
        Strings.text(
            "bookmarks.sets.needsSource",
            "Choose a Source view in a saved local file, then try again."))

    @MainActor static func capture(document: TextDocument, editor: TTEditor, line: Int) throws -> Self {
        guard document.isOpen, !document.hasPendingRelocation, let url = document.diskURL,
            TextOpenRequest.validPath(url.path), let saved = document.diskReadIdentity,
            let current = SourceRangeLink.currentFile(url), SourceRangeLink.matchesSavedFile(current, saved),
            let version = SourceRangeLink.version(of: document),
            line > 0, line <= Int(Int32.max),
            editor.exactByte(line: line, column: 1, tabWidth: editor.locationTabWidth) != NSNotFound
        else { throw needsSource }
        let label = String(format: Strings.text("bookmarks.sets.lineLabel", "Line %@"), Strings.number(line))
        return Self(label: label, path: url.path, line: line, encoding: document.savedFormat.encoding, version: version)
    }

    /// Locate changes the location of this mark. Metadata belongs to the mark's stable identity.
    func located(at target: Self) -> Self {
        var copy = target
        copy.id = id
        copy.label = label
        copy.note = note
        return copy
    }
}

struct NamedBookmarkSet: Codable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var marks: [NamedLineBookmark] = []
}

struct NamedBookmarkLibrary: VersionedLibrary, Equatable, Sendable {
    var version = 1
    var sets: [NamedBookmarkSet] = []
    static let maximumBytes = 1_048_576
    static let libraryContext = "Named Bookmark Sets"
    static var librarySizeError: Error {
        WorkspaceError.invalid(
            Strings.text(
                "bookmarks.sets.limit",
                "Keep up to 100 sets and 1,000 bookmarks within the 1 MiB library limit."))
    }

    func validate() throws {
        func valid(_ text: String, maximum: Int) -> Bool {
            !text.isEmpty && text.utf8.count <= maximum
                && text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        }
        guard version == 1, sets.count <= 100, sets.reduce(0, { $0 + $1.marks.count }) <= 1000,
            Set(sets.map(\.id)).count == sets.count
        else { throw Self.librarySizeError }
        guard Set(sets.map { $0.name.lowercased() }).count == sets.count else {
            throw WorkspaceError.invalid(
                Strings.text("bookmarks.sets.duplicateName", "A set already uses that name. Choose another name."))
        }
        var ids = Set<UUID>()
        for set in sets {
            guard valid(set.name, maximum: 256), set.name == set.name.trimmingCharacters(in: .whitespacesAndNewlines)
            else {
                throw WorkspaceError.invalid(
                    Strings.text("bookmarks.sets.nameLimit", "Enter a set name of up to 256 UTF-8 bytes on one line."))
            }
            for mark in set.marks {
                guard ids.insert(mark.id).inserted, TextOpenRequest.validPath(mark.path), mark.path.utf8.count <= 4096,
                    (1...Int(Int32.max)).contains(mark.line), mark.version.utf8.count == 64,
                    mark.version.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                else {
                    throw WorkspaceError.invalid(
                        Strings.text("bookmarks.sets.invalidLocation", "The saved bookmark location is invalid."))
                }
                guard valid(mark.label, maximum: 256),
                    mark.label == mark.label.trimmingCharacters(in: .whitespacesAndNewlines),
                    mark.note.map({ valid($0, maximum: 1024) }) ?? true
                else {
                    throw WorkspaceError.invalid(
                        Strings.text(
                            "bookmarks.sets.fieldsLimit",
                            "Enter a one-line label of up to 256 UTF-8 bytes and an optional one-line note of up to 1,024 UTF-8 bytes."
                        ))
                }
            }
        }
    }
}

struct NamedBookmarkStore: Sendable {
    let url: URL
    init(url: URL = AppStorage.url(.namedBookmarkSets)) { self.url = url }

    private func bytes() throws -> Data? {
        do { return try PrivateFileStore.read(url, maximumBytes: NamedBookmarkLibrary.maximumBytes) } catch
            where error.isFileNotFound
        { return nil }
    }

    func read() throws -> NamedBookmarkLibrary {
        try bytes().map { try NamedBookmarkLibrary.decode($0) } ?? NamedBookmarkLibrary()
    }

    func save(_ value: NamedBookmarkLibrary, replacing prior: NamedBookmarkLibrary) throws {
        let next = try value.encoded(), expected = try prior.encoded()
        try PrivateFileStore.prepareDirectory(url.deletingLastPathComponent())
        let fd = try PrivateFileStore.directoryDescriptor(for: url)
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw FormFailure.busy }
        let old = try bytes()
        let stale = WorkspaceError.invalid(
            Strings.text(
                "bookmarks.sets.libraryChanged",
                "Bookmark sets changed in another window. Close and reopen Named Bookmark Sets to see the latest entries."
            ))
        guard try old.map({ try NamedBookmarkLibrary.hasSameFields($0, as: expected) }) ?? prior.sets.isEmpty else {
            throw stale
        }
        try PrivateFileStore.write(
            next, to: url, maximumBytes: NamedBookmarkLibrary.maximumBytes,
            beforeCommit: { guard try bytes() == old else { throw stale } }, requireMissing: old == nil)
    }
}
