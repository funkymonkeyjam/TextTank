// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import os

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

    package init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        folders = try values.decode([URL].self, forKey: .folders)
        recent = try values.decode([URL].self, forKey: .recent)
        languageTools = try values.decodeIfPresent([String: WorkspaceLanguageTool].self, forKey: .languageTools)
        gitFolders = try values.decodeIfPresent([URL].self, forKey: .gitFolders)
        navigationFavorites = try values.decodeIfPresent([NavigationFavorite].self, forKey: .navigationFavorites)
        // Legacy workspaces omit this key. A present but null policy is unreadable.
        if values.contains(.privateFolders) {
            privateFolders = try values.decode([NavigationFavorite].self, forKey: .privateFolders)
        }
    }

    package var version: Int
    package var folders: [URL]
    package var languageTools: [String: WorkspaceLanguageTool]?
    package var gitFolders: [URL]?
    package var navigationFavorites: [NavigationFavorite]?
    /// Independent of workspace membership. Removing a folder never removes its protection.
    package var privateFolders: [NavigationFavorite]?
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
        if let privateFolders {
            guard !privateFolders.isEmpty, privateFolders.count <= NavigationFavorite.limit,
                Set(privateFolders.map { Data($0.path.utf8) }).count == privateFolders.count
            else { throw RecentPrivacy.changed }
            for folder in privateFolders { try folder.validatePrivateFolder() }
        }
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
    fileprivate func validatePrivateFolder() throws {
        try validateRecord()
        guard directory, !path.contains("//"), path == "/" || !path.hasSuffix("/"),
            path.utf8.count < Int(PATH_MAX), Int32(exactly: device) != nil, device != 0,
            (0..<1_000_000_000).contains(birthNanoseconds)
        else { throw RecentPrivacy.changed }
    }
    fileprivate func isFolder(_ info: stat, exact: Bool) -> Bool {
        let birth = info.st_birthtimespec
        let sameBirth = birthSeconds == birth.tv_sec && birthNanoseconds == birth.tv_nsec
        let sameDevice = device == Int64(info.st_dev)
        // Be conservative when filtering after a remount or a changed creation date.
        return directory && info.st_mode & S_IFMT == S_IFDIR && inode == info.st_ino
            && (exact ? sameDevice && sameBirth : sameDevice || sameBirth)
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

/// DS-97, DS-100, DS-105, DS-107. Only disclosure through recents depends on these checks.
/// The saved path stays excluded even after replacement. Inspect ancestors to recognize
/// the original folder after a rename. Ambiguous items never become suggestions.
private struct RecentPrivacy: Sendable {
    static var changed: WorkspaceError {
        .invalid(Strings.text("privacy.changedFolder", "The folder or workspace changed. Review the folders again."))
    }
    private let folders: [NavigationFavorite]
    private let paths: [(exact: String, folded: String)]
    init(_ records: [NavigationFavorite]?) {
        folders = records ?? []
        paths = folders.map { (FileResidency.noFollowPath($0.path), Self.key($0.path)) }
    }
    private static func key(_ path: String) -> String {
        FileResidency.noFollowPath(path).folding(options: .caseInsensitive, locale: nil)
            .precomposedStringWithCanonicalMapping
    }

    // A stalled metadata request cannot hold a menu open or multiply outstanding workers.
    enum Decision: Sendable { case allowed, excluded, unknown }
    private static let slot = DispatchSemaphore(value: 1)
    private static func inspect(
        until deadline: DispatchTime, _ work: @escaping @Sendable () throws -> Decision
    ) -> Decision {
        guard DispatchTime.now() < deadline, slot.wait(timeout: .now()) == .success else { return .unknown }
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock(initialState: Decision.unknown)
        DispatchQueue.global(qos: .userInitiated).async {
            let decision = (try? FileResidency.withoutDownloads(work)) ?? .unknown
            result.withLock { $0 = decision }
            slot.signal()
            done.signal()
        }
        guard done.wait(timeout: deadline) == .success else { return .unknown }
        return result.withLock { $0 }
    }

    static func current(_ folder: NavigationFavorite) -> Bool {
        inspect(until: .now() + .milliseconds(25)) {
            guard FileResidency.onLocalMount(folder.path) else { return .unknown }
            let fd = open(FileResidency.noFollowPath(folder.path), O_EVTONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { return .unknown }
            defer { close(fd) }
            var info = stat(), volume = statfs()
            guard fstat(fd, &info) == 0, folder.isFolder(info, exact: true),
                info.st_flags & UInt32(SF_DATALESS) == 0,
                fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0
            else { return .unknown }
            return .allowed
        } == .allowed
    }

    func check(_ url: URL, until deadline: DispatchTime = .now() + .milliseconds(25)) -> Decision {
        guard !folders.isEmpty else { return .allowed }
        guard (try? WorkspaceStore.validateLocalURL(url)) != nil else { return .unknown }
        let path = FileResidency.noFollowPath(url.path)
        guard path.utf8.count < Int(PATH_MAX), !path.contains("//"), !path.split(separator: "/").contains(".")
        else { return .unknown }
        // Folded-only overlap may name an unrelated folder on a case-sensitive volume.
        // Hide a doubtful suggestion, but only prune an exact path or a confirmed ancestor.
        let key = Self.key(path)
        let ambiguous = paths.contains { _, folded in
            folded == "/" || key == folded || key.utf8.starts(with: (folded + "/").utf8)
        }
        if ambiguous
            && paths.contains(where: { exact, _ in
                exact == "/" || path.utf8.elementsEqual(exact.utf8) || path.utf8.starts(with: (exact + "/").utf8)
            })
        {
            return .excluded
        }
        return Self.inspect(until: min(deadline, .now() + .milliseconds(25))) {
            guard FileResidency.onLocalMount(path) else { return .unknown }
            let flags = O_EVTONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK
            let fd = open(path, flags)
            guard fd >= 0 else { return .unknown }
            defer { close(fd) }
            var file = stat(), volume = statfs()
            guard fstat(fd, &file) == 0, file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1,
                file.st_flags & UInt32(SF_DATALESS) == 0,
                fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
                try URL(fileURLWithPath: path, isDirectory: false).resourceValues(forKeys: [.isAliasFileKey])
                    .isAliasFile == false
            else { return .unknown }
            var ancestor = (path as NSString).deletingLastPathComponent
            for _ in 0..<64 {
                let parent = open(ancestor, flags | O_DIRECTORY)
                guard parent >= 0 else { return .unknown }
                defer { close(parent) }
                var info = stat()
                guard fstat(parent, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0
                else { return .unknown }
                if folders.contains(where: { $0.isFolder(info, exact: false) }) { return .excluded }
                if ancestor == "/" {
                    guard !ambiguous else { return .unknown }
                    let latest = open(path, flags)
                    guard latest >= 0 else { return .unknown }
                    defer { close(latest) }
                    var after = stat()
                    return fstat(latest, &after) == 0 && FileSignature(file) == FileSignature(after)
                        ? .allowed : .unknown
                }
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
            return .unknown
        }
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
    private var lastSignature: FileSignature?
    private var uncertain = false
    private var privacy = RecentPrivacy(nil)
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
            let sample = try PrivateFileStore.readSample(url, maximumBytes: SizePolicy.standard.workspacePreferences)
            let data = sample.data
            guard let after = sample.after, FileSignature(after) == FileSignature(sample.before) else {
                throw RecentPrivacy.changed
            }
            try PersistedFormat.check(data, context: "Saved workspace")
            let decoded = try JSONDecoder().decode(WorkspaceBrowserState.self, from: data)
            try decoded.validate()
            lastBytes = data
            lastSignature = FileSignature(after)
            privacy = RecentPrivacy(decoded.privateFolders)
            state = decoded
        } catch  where error.isFileNotFound {} catch { loadError = error }
    }

    /// A newer writer may have excluded more folders. Never use older permissions when
    /// the saved state changed or a publication could not be confirmed.
    package var recentPolicyUnavailable: Bool {
        guard !uncertain, loadError == nil else { return true }
        var info = stat()
        if lstat(url.path, &info) != 0 { return errno != ENOENT || lastSignature != nil }
        return info.st_mode & S_IFMT != S_IFREG || lastSignature != FileSignature(info)
    }
    package func allowsRecent(_ url: URL) -> Bool {
        guard !recentPolicyUnavailable else { return false }
        guard state.privateFolders != nil else { return true }
        return privacy.check(url) == .allowed && !recentPolicyUnavailable
    }
    package func visibleRecents(_ urls: [URL]) -> [URL] {
        let deadline = DispatchTime.now() + .milliseconds(50)
        guard !recentPolicyUnavailable else { return [] }
        guard state.privateFolders != nil else { return urls }
        var visible: [URL] = []
        for url in urls {
            guard DispatchTime.now() < deadline else { break }
            if privacy.check(url, until: deadline) == .allowed { visible.append(url) }
        }
        return recentPolicyUnavailable ? [] : visible
    }
    package func setPrivate(_ enabled: Bool, folder: NavigationFavorite, expected: WorkspaceBrowserState) throws {
        guard expected == state, !recentPolicyUnavailable else { throw RecentPrivacy.changed }
        var next = state
        var folders = next.privateFolders ?? []
        if enabled {
            try folder.validatePrivateFolder()
            guard
                next.folders.contains(where: { WorkspaceBrowserState.identity($0).utf8.elementsEqual(folder.path.utf8) }
                ),
                !folders.contains(where: { $0.path.utf8.elementsEqual(folder.path.utf8) }),
                RecentPrivacy.current(folder)
            else { throw RecentPrivacy.changed }
            guard folders.count < NavigationFavorite.limit else {
                throw WorkspaceError.invalid(Strings.text("privacy.folderLimit", "You can protect up to 100 folders."))
            }
            folders.append(folder)
        } else {
            // A missing or moved folder must still be removable by its exact saved record.
            guard let index = folders.firstIndex(of: folder) else { throw RecentPrivacy.changed }
            folders.remove(at: index)
        }
        next.privateFolders = folders.isEmpty ? nil : folders
        if enabled {
            let policy = RecentPrivacy(folders)
            // Do not erase unrelated recent entries just because they were unavailable.
            let deadline = DispatchTime.now() + .milliseconds(50)
            next.recent.removeAll { policy.check($0, until: deadline) == .excluded }
        }
        try publish(next) {
            guard expected == self.state, !enabled || RecentPrivacy.current(folder) else { throw RecentPrivacy.changed }
        }
    }
    package func save(_ value: WorkspaceBrowserState) throws {
        guard value.privateFolders == state.privateFolders,
            value.privateFolders == nil || value.recent == state.recent
        else { throw RecentPrivacy.changed }
        try publish(value)
    }
    private func publish(_ value: WorkspaceBrowserState, recheck: () throws -> Void = {}) throws {
        guard !uncertain else { throw RecentPrivacy.changed }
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
        let published: Int32?
        do {
            published = try PrivateFileStore.write(
                bytes, to: url, maximumBytes: SizePolicy.standard.workspacePreferences,
                temporaryPrefix: ".workspace-",
                synchronizeDirectory: value.privateFolders != state.privateFolders
                    ? PrivateFileStore.flushToStorage : nil,
                beforeCommit: {
                    let current: Data?
                    do {
                        current = try PrivateFileStore.read(url, maximumBytes: SizePolicy.standard.workspacePreferences)
                    } catch  where error.isFileNotFound { current = nil }
                    guard current == lastBytes else {
                        throw WorkspaceError.invalid(
                            "Workspace folders changed on disk. Restart TextTank before changing them.")
                    }
                },
                beforePublication: {
                    try recheck()
                    guard !recentPolicyUnavailable else { throw RecentPrivacy.changed }
                }, requireMissing: lastBytes == nil, retainingDescriptor: true)
        } catch let error as PublishedFileSyncFailure {
            uncertain = true
            throw error
        }
        guard let published else {
            uncertain = true
            throw RecentPrivacy.changed
        }
        var info = stat(), retained = stat()
        let sampled = fstat(published, &retained)
        guard close(published) == 0, sampled == 0, lstat(url.path, &info) == 0,
            info.st_mode & S_IFMT == S_IFREG, FileSignature(info) == FileSignature(retained)
        else {
            uncertain = true
            throw RecentPrivacy.changed
        }
        lastSignature = FileSignature(info)
        lastBytes = bytes
        privacy = RecentPrivacy(value.privateFolders)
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
        guard !recentPolicyUnavailable else { throw RecentPrivacy.changed }
        var next = state
        let decision = privacy.check(file)
        let file = file.standardizedFileURL
        // Foundation can change /private/var to /var while the file exists, then
        // retain /private after a move. Compare both spellings without following links.
        func recentKey(_ url: URL) -> Data {
            Data(FileResidency.noFollowPath(WorkspaceBrowserState.identity(url)).utf8)
        }
        let previous = old.map(recentKey), destination = recentKey(file)
        next.recent.removeAll {
            let key = recentKey($0)
            return key == previous || (decision != .unknown && key == destination)
        }
        if decision == .allowed { next.recent.insert(file, at: 0) }
        next.recent = Array(next.recent.prefix(100))
        guard next != state else { return }
        try publish(next) {
            if decision == .allowed && self.privacy.check(file) != .allowed { throw RecentPrivacy.changed }
        }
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
