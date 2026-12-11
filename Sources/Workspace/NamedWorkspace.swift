// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import TextTankCore

/// Metadata of a local item. Birth time distinguishes an inode reused after deletion.
struct WorkspaceLocationIdentity: Codable, Equatable, Sendable {
    let device: Int64
    let inode: UInt64
    let createdSeconds: Int
    let createdNanoseconds: Int

    static func inspect(_ url: URL, directory: Bool) throws -> Self {
        let info = try metadata(url, directory: directory)
        return Self(
            device: Int64(info.st_dev), inode: UInt64(info.st_ino),
            createdSeconds: info.st_birthtimespec.tv_sec, createdNanoseconds: info.st_birthtimespec.tv_nsec)
    }

    static func metadata(_ url: URL, directory: Bool) throws -> stat {
        try WorkspaceStore.validateLocalURL(url)
        return try FileResidency.withoutDownloads {
            let kind = directory ? S_IFDIR : S_IFREG
            let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | (directory ? O_DIRECTORY : 0)
            var before = stat()
            guard lstat(url.path, &before) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard before.st_mode & S_IFMT == kind else { throw WorkspaceError.unsafeLocation }
            guard before.st_flags & UInt32(SF_DATALESS) == 0 else { throw FileResidency.Failure.onlineOnly }
            let fd = Darwin.open(FileResidency.noFollowPath(url.path), flags)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            var info = stat(), volume = statfs()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == kind,
                info.st_dev == before.st_dev, info.st_ino == before.st_ino,
                fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0
            else { throw WorkspaceError.unsafeLocation }
            guard info.st_flags & UInt32(SF_DATALESS) == 0 else { throw FileResidency.Failure.onlineOnly }
            return info
        }
    }
}

/// Compose a single line of review text even when a file name contains a line break or a direction override.
enum WorkspaceReferencePresentation {
    static func singleLine(_ value: String) -> String {
        var result = ""
        let controls = CharacterSet.controlCharacters.union(.newlines)
        for scalar in value.unicodeScalars {
            if scalar == "\\" {
                result += "\\\\"
            } else if controls.contains(scalar) {
                result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}

/// File references and presentation state only. Never restore a recovery record or a session snapshot here.
struct NamedWorkspace: Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var session: LastSessionLayout
    var folders: [URL]
    var searches: [NamedFolderSearch]

    // Absent in older saved definitions; only the user's explicit review can accept a path-only match.
    var identities: [String: WorkspaceLocationIdentity]?

    // JSON object keys and Swift String equality otherwise collapse NFC/NFD names.
    fileprivate static func pathKey(_ path: String) -> String { Data(path.utf8).base64EncodedString() }

    fileprivate static func pathComponents(_ path: String) -> [String] {
        path.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
    }

    static func documentURL(_ file: LastSessionLayout.File) -> URL {
        URL(fileURLWithFileSystemRepresentation: file.path, isDirectory: false, relativeTo: nil)
    }

    fileprivate var references: [(label: String, url: URL, directory: Bool)] {
        folders.map { (Strings.text("workspace.relink.folder", "Folder"), $0, true) }
            + session.files.map {
                (
                    Strings.text("workspace.relink.document", "Document"),
                    Self.documentURL($0), false
                )
            }
            + searches.compactMap { search in
                search.settings.folder.map {
                    (String(format: Strings.text("workspace.relink.search", "Search “%@”"), search.name), $0, true)
                }
            }
    }

    func capturingIdentities() throws -> Self {
        try validate()
        var result = self
        var found = [String: WorkspaceLocationIdentity]()
        for ref in references {
            try Task.checkCancellation()
            if found[Self.pathKey(ref.url.path)] == nil {
                found[Self.pathKey(ref.url.path)] = try? WorkspaceLocationIdentity.inspect(
                    ref.url, directory: ref.directory)
            }
        }
        result.identities = found.isEmpty ? nil : found
        return result
    }

    fileprivate static func checkPath(_ url: URL) throws {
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
            let url = Self.documentURL(file)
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
        if let identities {
            let known = Set(references.map { Self.pathKey($0.url.path) })
            guard identities.count <= 300, identities.allSatisfy({ known.contains($0.key) && $0.value.inode > 0 })
            else {
                throw WorkspaceError.invalid(
                    Strings.text("workspace.relink.invalidIDs", "The saved workspace has invalid file identities."))
            }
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

    fileprivate func replacing(_ paths: [String: URL], identities newIdentities: [String: WorkspaceLocationIdentity])
        throws -> Self
    {
        var updated = self
        let files = try session.files.map { file in
            guard let destination = paths[Self.pathKey(file.path)] else { return file }
            return try LastSessionLayout.File(id: file.id, url: destination, encoding: file.encoding)
        }
        updated.session = try LastSessionLayout(files: files, layout: session.layout)
        updated.folders = folders.map { paths[Self.pathKey($0.path)] ?? $0 }
        updated.searches = searches.map { search in
            var settings = search.settings
            settings.folder = settings.folder.map { paths[Self.pathKey($0.path)] ?? $0 }
            return NamedFolderSearch(id: search.id, name: search.name, settings: settings)
        }
        var ids = identities ?? [:]
        for key in paths.keys { ids.removeValue(forKey: key) }
        for (key, value) in newIdentities { ids[key] = value }
        updated.identities = ids.isEmpty ? nil : ids
        try updated.validate()
        return updated
    }
}

/// A preview is a value. Only selected, reviewed paths can enter the private definition.
struct WorkspaceRelinkReview: Sendable {
    enum Match: Sendable {
        case selected, selectedReplacement, confirmed, pathOnly, missing, different, unavailable
        var title: String {
            switch self {
            case .selected: return Strings.text("workspace.relink.selected", "Chosen location")
            case .selectedReplacement:
                return Strings.text("workspace.relink.selectedReplacement", "Chosen replacement for a different item")
            case .confirmed: return Strings.text("workspace.relink.confirmed", "Identity matches")
            case .pathOnly:
                return Strings.text("workspace.relink.pathOnly", "Path matches; original identity unavailable")
            case .missing: return Strings.text("workspace.relink.missing", "Missing — use Locate separately")
            case .different: return Strings.text("workspace.relink.different", "Different item — use Locate separately")
            case .unavailable:
                return Strings.text("workspace.relink.unavailable", "Unavailable or unsafe — check in Finder")
            }
        }
    }

    struct Row: Sendable {
        let label: String
        let old: URL
        let destination: URL
        let directory: Bool
        let identity: WorkspaceLocationIdentity?
        let match: Match
    }

    let original: NamedWorkspace
    let rows: [Row]

    init(_ entry: NamedWorkspace, from old: URL, to new: URL) throws {
        try entry.validate()
        try NamedWorkspace.checkPath(old)
        try NamedWorkspace.checkPath(new)
        let refs = entry.references
        guard let selected = refs.first(where: { $0.url.path.utf8.elementsEqual(old.path.utf8) }) else {
            throw WorkspaceError.invalid("That location is no longer in this workspace. Choose another entry.")
        }
        let root = NamedWorkspace.pathComponents(old.path)
        self.original = entry
        self.rows = try refs.compactMap { ref in
            try Task.checkCancellation()
            let exact = old.path.utf8.elementsEqual(ref.url.path.utf8)
            let components = NamedWorkspace.pathComponents(ref.url.path)
            guard
                exact
                    || (selected.directory && components.count > root.count
                        && zip(components, root).allSatisfy { $0.utf8.elementsEqual($1.utf8) })
            else { return nil }
            let suffix = components.dropFirst(root.count).joined(separator: "/")
            let destination =
                exact
                ? new
                : URL(
                    fileURLWithFileSystemRepresentation: (new.path.hasSuffix("/") ? new.path : new.path + "/") + suffix,
                    isDirectory: ref.directory, relativeTo: nil)
            try NamedWorkspace.checkPath(destination)
            let expected = entry.identities?[NamedWorkspace.pathKey(ref.url.path)]
            let identity: WorkspaceLocationIdentity?
            let match: Match
            do {
                let actual = try WorkspaceLocationIdentity.inspect(destination, directory: ref.directory)
                identity = actual
                if exact {
                    match = expected != nil && expected != actual ? .selectedReplacement : .selected
                } else {
                    match = expected.map { $0 == actual ? .confirmed : .different } ?? .pathOnly
                }
            } catch {
                if exact { throw error }
                identity = nil
                match = (error as? POSIXError)?.code == .ENOENT ? .missing : .unavailable
            }
            return Row(
                label: ref.label, old: ref.url, destination: destination, directory: ref.directory,
                identity: identity, match: match)
        }
    }

    private func chosenRows(includePathMatches: Bool) -> [Row] {
        rows.filter {
            switch $0.match {
            case .selected, .selectedReplacement, .confirmed: return true
            case .pathOnly: return includePathMatches
            default: return false
            }
        }
    }

    func requireCurrent(
        includePathMatches: Bool,
        inspect: (URL, Bool) throws -> WorkspaceLocationIdentity = WorkspaceLocationIdentity.inspect
    ) throws {
        for row in chosenRows(includePathMatches: includePathMatches) {
            try Task.checkCancellation()
            let changed = WorkspaceError.invalid(
                Strings.text(
                    "workspace.relink.invalidated",
                    "A reviewed location changed. Use Locate to review its new location again."))
            guard let identity = row.identity, try inspect(row.destination, row.directory) == identity else {
                throw changed
            }
            // The existing session codec standardizes documents. Check the actual reopen spelling too
            // when Foundation changes its bytes, both on Apply and immediately before publication.
            if !row.directory {
                let reopen = URL(fileURLWithPath: row.destination.standardizedFileURL.path, isDirectory: false)
                if !reopen.path.utf8.elementsEqual(row.destination.path.utf8),
                    (try? inspect(reopen, false)) != identity
                {
                    throw changed
                }
            }
        }
    }

    func applied(includePathMatches: Bool) throws -> NamedWorkspace {
        try requireCurrent(includePathMatches: includePathMatches)
        var paths = [String: URL]()
        var ids = [String: WorkspaceLocationIdentity]()
        for row in chosenRows(includePathMatches: includePathMatches) {
            paths[NamedWorkspace.pathKey(row.old.path)] = row.destination
            // LastSessionLayout.File stores a standardized path. Retain the folder URL spelling as saved.
            let storedPath = row.directory ? row.destination.path : row.destination.standardizedFileURL.path
            ids[NamedWorkspace.pathKey(storedPath)] = row.identity
        }
        return try original.replacing(paths, identities: ids)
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

    func save(
        _ entries: [NamedWorkspace], replacing expected: [NamedWorkspace], validateTargets: () throws -> Void = {}
    ) throws {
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
        guard try current.map({ try Library.hasSameFields($0, as: prior) }) ?? expected.isEmpty else { throw changed }
        try PrivateFileStore.write(
            data, to: url, maximumBytes: Library.maximumBytes,
            beforeCommit: {
                guard try bytes() == current else { throw changed }
                try validateTargets()
            }, requireMissing: current == nil)
    }
}
