// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

package struct WorkspaceLanguageTool: Codable, Equatable, Sendable {
    package let executable: String
    package let arguments: [String]
    package init(executable: String, arguments: [String]) {
        self.executable = executable
        self.arguments = arguments
    }
    package func validate() throws {
        try ConfiguredRun(name: "Language server", executable: executable, arguments: arguments).validate()
    }
}

/// Persisted format, version 1; see "Persisted formats" in docs/architecture.md. A new field
/// must be Optional or decoded with decodeIfPresent in an extension, or old files stop loading.
package struct WorkspaceBrowserState: Codable, Equatable {
    package init(version: Int = 1, folders: [URL] = [], recent: [URL] = []) {
        self.version = version
        self.folders = folders
        self.recent = recent
    }

    package var version: Int
    package var folders: [URL]
    package var languageTools: [String: WorkspaceLanguageTool]?
    package var gitFolders: [URL]?
    package var navigationFavorites: [NavigationFavorite]?
    package var recent: [URL]
    package func workspaceFolder(for file: URL) -> URL? {
        let path = Self.identity(file)
        return folders.filter {
            let folder = Self.identity($0)
            return path.utf8.starts(with: (folder == "/" ? folder : folder + "/").utf8)
        }.max { Self.identity($0).utf8.count < Self.identity($1).utf8.count }
    }
    package func gitFolder(for file: URL) -> URL? {
        guard let enabled = gitFolders, !enabled.isEmpty, let root = workspaceFolder(for: file) else { return nil }
        return enabled.contains { Self.identity($0) == Self.identity(root) } ? root : nil
    }
    package func validate() throws {
        guard version == 1, folders.count <= 100, recent.count <= 100 else {
            throw WorkspaceError.invalid("Unsupported workspace browser data.")
        }
        let favorites = navigationFavorites ?? []
        guard favorites.count <= NavigationFavorite.limit,
            Set(favorites.map { Data($0.path.utf8) }).count == favorites.count
        else { throw WorkspaceError.invalid("Invalid sidebar favorites list.") }
        for favorite in favorites { try favorite.validateRecord() }
        for (path, tool) in languageTools ?? [:] {
            guard folders.contains(where: { Self.identity($0) == path }) else {
                throw WorkspaceError.invalid("Language tools belong to a saved workspace folder.")
            }
            try tool.validate()
        }
        let enabled = gitFolders ?? []
        guard Set(enabled.map(Self.identity)).isSubset(of: Set(folders.map(Self.identity))) else {
            throw WorkspaceError.invalid("Git change marks require an added workspace folder.")
        }
        for urls in [folders, recent, enabled] {
            for url in urls { try WorkspaceStore.validateLocalURL(url) }
            guard Set(urls.map(Self.identity)).count == urls.count else {
                throw WorkspaceError.invalid("Duplicate workspace paths.")
            }
        }
    }
}
extension WorkspaceBrowserState {
    /// The one rule for "the same folder or file": the standardized path. A trailing slash
    /// or a `localhost` host is a different URL but not a different entry.
    static package func identity(_ url: URL) -> String { url.standardizedFileURL.path }
}
/// A navigation reference has no write, tool or workspace-root authority.
package struct NavigationFavorite: Codable, Equatable, Sendable {
    static package let limit = 100
    package let path: String
    package let directory: Bool
    private let device: Int64
    private let inode: UInt64
    private let birthSeconds: Int
    private let birthNanoseconds: Int
    package var url: URL { URL(fileURLWithPath: path, isDirectory: directory) }
    package static var stale: WorkspaceError {
        .invalid(
            Strings.text("favorites.stale", "This favorite moved or changed. Remove it and add its current location."))
    }

    package init(at url: URL) throws {
        try WorkspaceStore.validateLocalURL(url)
        let path = url.standardizedFileURL.path
        let info = try FileResidency.withoutDownloads {
            try FileResidency.requireLocal(url)
            let fd = open(FileResidency.noFollowPath(path), O_EVTONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw FileOperationFailure(errno, operation: "inspect favorite", path: path) }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else {
                throw FileOperationFailure(errno, operation: "identify favorite", path: path)
            }
            guard [S_IFDIR, S_IFREG].contains(info.st_mode & S_IFMT) else { throw WorkspaceError.unsafeLocation }
            return info
        }
        self.path = path
        directory = info.st_mode & S_IFMT == S_IFDIR
        device = Int64(info.st_dev)
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }

    func validateRecord() throws {
        guard path.hasPrefix("/"), path.utf8.count <= Int(PATH_MAX), !path.utf8.contains(0),
            !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }), inode > 0
        else { throw WorkspaceError.invalid("Invalid sidebar favorite.") }
    }
    package func validateTarget() throws {
        do {
            guard try Self(at: url) == self else { throw Self.stale }
        } catch let failure as FileResidency.Failure { throw failure } catch { throw Self.stale }
    }
    package func refersTo(_ signature: FileSignature?) -> Bool {
        signature?.inode == inode && signature?.device == device
    }
    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path.utf8.elementsEqual(rhs.path.utf8) && lhs.directory == rhs.directory && lhs.device == rhs.device
            && lhs.inode == rhs.inode && lhs.birthSeconds == rhs.birthSeconds
            && lhs.birthNanoseconds == rhs.birthNanoseconds
    }
}
package struct WorkspaceBrowserEntry: Equatable {
    package init(url: URL, directory: Bool) {
        self.url = url
        self.directory = directory
    }

    package let url: URL
    package let directory: Bool
}
package struct WorkspaceDirectoryListing {
    package init(entries: [WorkspaceBrowserEntry] = [], skipped: Int = 0, truncated: Bool = false) {
        self.entries = entries
        self.skipped = skipped
        self.truncated = truncated
    }

    package var entries: [WorkspaceBrowserEntry]
    package var skipped: Int
    package var onlineOnly = 0
    package mutating func skipMetadataFailure(_ code: Int32) {
        if code == EDEADLK { onlineOnly += 1 } else { skipped += 1 }
    }
    package var truncated: Bool
}

/// Persistent folder and recent-file identities only; loading never opens files,
/// interprets document content or executes extensions/processes.
final package class WorkspaceBrowserStore {
    private var lastBytes: Data?
    private(set) package var state = WorkspaceBrowserState()
    package let loadState: StoreLoadState
    private(set) package var loadError: Error? {
        get { loadState.error }
        set { loadState.error = newValue }
    }
    package let url: URL
    package init(url: URL) {
        self.url = url
        loadState = StoreLoadState(url: url, displayName: "Saved workspace")
        do {
            let data = try WorkspaceStore.readRegularFile(url, maximumBytes: SizePolicy.standard.workspacePreferences)
            try PersistedFormat.check(data, context: "Saved workspace")
            let decoded = try JSONDecoder().decode(WorkspaceBrowserState.self, from: data)
            try decoded.validate()
            lastBytes = data
            state = decoded
        } catch  where error.isFileNotFound {} catch { loadError = error }
    }
    package func save(_ value: WorkspaceBrowserState) throws {
        guard loadError == nil else {
            throw WorkspaceError.invalid(
                "The saved workspace could not be read. Its original bytes are preserved; repair or move that configuration before saving workspace changes."
            )
        }
        try value.validate()
        try PrivateFileStore.prepareDirectory(url.deletingLastPathComponent())
        let bytes = try JSONEncoder().encode(value)
        let directory = try PrivateFileStore.directoryDescriptor(for: url)
        defer { close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else {
            throw FileOperationFailure(errno, operation: "lock workspace folders", path: url.path)
        }
        try PrivateFileStore.write(
            bytes, to: url, maximumBytes: SizePolicy.standard.workspacePreferences,
            temporaryPrefix: ".workspace-",
            beforeCommit: {
                let current: Data?
                do {
                    current = try PrivateFileStore.read(url, maximumBytes: SizePolicy.standard.workspacePreferences)
                } catch  where error.isFileNotFound { current = nil }
                guard current == lastBytes else {
                    throw WorkspaceError.invalid(
                        "Workspace folders changed on disk. Restart TextTank before changing them.")
                }
            }, requireMissing: lastBytes == nil)
        lastBytes = bytes
        state = value
        loadError = nil
    }
    package func addFolder(_ folder: URL) throws {
        try FileResidency.withoutDownloads {
            try WorkspaceStore.validateLocalURL(folder)
            try FileResidency.requireLocal(folder)
            // Only checks that the folder can be listed; nothing is enumerated.
            closedir(try Self.openDirectory(folder).stream)
        }
        let path = folder.standardizedFileURL
        if contains(folder) { return }
        var next = state
        next.folders.append(path)
        try save(next)
    }
    /// Whether `folder` is one of the saved roots, by path.
    package func contains(_ folder: URL) -> Bool {
        state.folders.contains { WorkspaceBrowserState.identity($0) == WorkspaceBrowserState.identity(folder) }
    }
    package func setGitMarks(_ enabled: Bool, for folder: URL) throws {
        guard contains(folder) else { throw WorkspaceError.invalid("Choose an added workspace folder.") }
        var next = state
        var roots = (next.gitFolders ?? []).filter {
            WorkspaceBrowserState.identity($0) != WorkspaceBrowserState.identity(folder)
        }
        if enabled { roots.append(folder.standardizedFileURL) }
        next.gitFolders = roots.isEmpty ? nil : roots
        try save(next)
    }
    package func setLanguageTool(_ tool: WorkspaceLanguageTool?, for folder: URL) throws {
        guard contains(folder) else { throw WorkspaceError.invalid("Choose an added workspace folder.") }
        try tool?.validate()
        var next = state
        var tools = next.languageTools ?? [:]
        tools[WorkspaceBrowserState.identity(folder)] = tool
        next.languageTools = tools.isEmpty ? nil : tools
        try save(next)
    }
    package func removeFolder(_ folder: URL) throws {
        var next = state
        next.languageTools?.removeValue(forKey: WorkspaceBrowserState.identity(folder))
        next.gitFolders?.removeAll { WorkspaceBrowserState.identity($0) == WorkspaceBrowserState.identity(folder) }
        next.folders.removeAll { WorkspaceBrowserState.identity($0) == WorkspaceBrowserState.identity(folder) }
        try save(next)
    }
    package func noteRecent(_ file: URL, replacing old: URL? = nil) throws {
        try WorkspaceStore.validateLocalURL(file)
        var next = state
        let file = file.standardizedFileURL
        let previous = old.map(WorkspaceBrowserState.identity)
        next.recent.removeAll {
            let key = WorkspaceBrowserState.identity($0)
            return key == previous || key == WorkspaceBrowserState.identity(file)
        }
        next.recent.insert(file, at: 0)
        next.recent = Array(next.recent.prefix(100))
        try save(next)
    }
    /// Entries read from one directory before the scan stops. Sorting needs every name, so
    /// this, not the display limit, bounds the work.
    static package let maximumScannedEntries = 20000
    static package let defaultListingLimit = 2000
    /// Opens the folder itself, never through a symbolic link. The stream owns the descriptor.
    fileprivate static func openDirectory(_ folder: URL) throws -> (
        stream: UnsafeMutablePointer<DIR>, descriptor: Int32
    ) {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            let code = errno
            var info = stat()
            if lstat(folder.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK {
                throw WorkspaceError.invalid(
                    "“\(folder.lastPathComponent)” is a symbolic link. Symbolic-link folders are not supported; choose the folder it points to instead."
                )
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        // fdopendir owns and closes this descriptor. Enumeration and metadata
        // checks share its identity even if a path is renamed during the scan.
        guard let dir = fdopendir(fd) else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return (dir, fd)
    }
    /// The first `limit` entries in display order: directories first, then by name. The
    /// whole directory is read (up to `maximumScannedEntries`) and sorted before the limit
    /// applies, so the entries shown do not depend on the order the filesystem returns them.
    /// `skipped` counts every hidden, symbolic-link or special entry that was read; those
    /// never count toward the limit.
    static package func list(_ folder: URL, limit: Int = defaultListingLimit, showHidden: Bool = false) throws
        -> WorkspaceDirectoryListing
    {
        try FileResidency.withoutDownloads {
            try WorkspaceStore.validateLocalURL(folder)
            try FileResidency.requireLocal(folder)
            return try listLocal(folder, limit: limit, showHidden: showHidden)
        }
    }
    private static func listLocal(_ folder: URL, limit: Int, showHidden: Bool) throws -> WorkspaceDirectoryListing {
        guard limit > 0 && limit <= 10000 else { throw WorkspaceError.invalid("Invalid directory listing limit.") }
        let (dir, fd) = try openDirectory(folder)
        defer { closedir(dir) }
        var result = WorkspaceDirectoryListing()
        var found: [(name: String, directory: Bool)] = []
        var seen = 0
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            seen += 1
            if seen > maximumScannedEntries {
                result.truncated = true
                break
            }
            if !showHidden && name.hasPrefix(".") {
                result.skipped += 1
                continue
            }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                result.skipMetadataFailure(errno)
                continue
            }
            let type = info.st_mode & S_IFMT
            guard type == S_IFREG || type == S_IFDIR else {
                result.skipped += 1
                continue
            }
            found.append((name, type == S_IFDIR))
        }
        found.sort {
            if $0.directory != $1.directory { return $0.directory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        if found.count > limit { result.truncated = true }
        result.entries = found.prefix(limit).map {
            WorkspaceBrowserEntry(
                url: folder.appendingPathComponent($0.name, isDirectory: $0.directory), directory: $0.directory)
        }
        return result
    }
}
