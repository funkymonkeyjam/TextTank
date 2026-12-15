// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import TextTankCore
import UniformTypeIdentifiers

/// DS-52, DS-97. Resolve a specific installation, not just a display name or bundle ID.
struct OpenWithApplication: Equatable, Sendable {
    let url: URL
    let bundle: FileSignature
    let executable: FileSignature
    let info: FileSignature

    static func inspect(_ url: URL) throws -> Self {
        guard url.pathExtension.lowercased() == "app", OpenWithFiles.visible(url.path),
            FileResidency.onLocalMount(url.path)
        else { throw OpenWithFailure.recipient }
        let bundle = try OpenWithFiles.signature(url, directory: true)
        let plist = url.appendingPathComponent("Contents/Info.plist", isDirectory: false)
        let info = try OpenWithFiles.signature(plist)
        guard info.size <= 2 * 1024 * 1024,
            let metadata = Bundle(url: url), let identifier = metadata.bundleIdentifier,
            !["app.texttank.editor", "com.apple.Terminal", "com.apple.AutomatorRunner"].contains(identifier),
            let binary = metadata.executableURL, binary.path.utf8.starts(with: (url.path + "/").utf8),
            access(binary.path, X_OK) == 0
        else { throw OpenWithFailure.recipient }
        return Self(url: url, bundle: bundle, executable: try OpenWithFiles.signature(binary), info: info)
    }
}

enum OpenWithFailure: LocalizedError {
    case recipient, saved, copy, folder, changed, limit
    var errorDescription: String? {
        switch self {
        case .recipient:
            return Strings.text(
                "openWith.recipientChanged", "The app is no longer available for this file. Choose Open With again.")
        case .saved:
            return Strings.text(
                "openWith.unavailable",
                "The saved file changed or isn’t available locally. Check it in Finder and review the document again.")
        case .copy:
            return Strings.text(
                "openWith.copyFailed",
                "Couldn’t verify the copy. Check the copies folder and the document encoding before trying again.")
        case .folder:
            return Strings.text(
                "openWith.folderFailed", "The copies folder isn’t available. Check the local TextTank support folder.")
        case .changed:
            return Strings.text("openWith.changed", "The document changed. Choose Open With again.")
        case .limit:
            return Strings.text(
                "openWith.limit",
                "The copies folder is full. Show the copies in Finder and move any you want to keep before trying again."
            )
        }
    }
}

struct OpenWithFiles: Sendable {
    static let maximumBytes = SizePolicy.standard.editorTransform * 4 + 4
    static let maximumFolders = 64
    static let maximumApps = 128

    struct Saved: Sendable {
        let url: URL
        let identity: FileSignature
        let digest: String

        /// Re-read even at a settled timestamp. Presentation can change ctime on its own.
        func verify() throws -> FileSignature {
            let start = try signature(url, document: true)
            guard start.device == identity.device, start.inode == identity.inode, start.size == identity.size,
                start.modifiedSeconds == identity.modifiedSeconds,
                start.modifiedNanoseconds == identity.modifiedNanoseconds, start.size <= maximumBytes
            else { throw OpenWithFailure.saved }
            try FileResidency.requireLocal(url)
            let sample = try WorkspaceStore.readChunks(
                of: url, maximumBytes: maximumBytes, matching: start, isCancelled: { Task.isCancelled }
            ) { _ in }
            guard sample.digest == digest, try signature(url, document: true) == start else {
                throw OpenWithFailure.saved
            }
            return start
        }
    }

    enum Version: Sendable {
        case saved(Saved)
        case copy(Data, FileFormat)
    }

    let support: URL
    let filename: String
    typealias Installed = @Sendable (OpenWithApplication) -> Bool
    static let checkInstallation: Installed = { (try? OpenWithApplication.inspect($0.url)) == $0 }
    var stillInstalled: Installed = Self.checkInstallation
    var folder: URL { support.appendingPathComponent("Open With Copies", isDirectory: true) }

    /// Reject invisible overrides and controls instead of giving misleading names to the chooser.
    static func visible(_ path: String) -> Bool {
        !path.unicodeScalars.contains { $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0) }
    }

    static func signature(_ url: URL, directory: Bool = false, document: Bool = false) throws -> FileSignature {
        try PrivateFileStore.validateLocalURL(url)
        guard FileResidency.onLocalMount(url.path) else { throw OpenWithFailure.saved }
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | (directory ? O_DIRECTORY : 0)
        let fd = open(FileResidency.noFollowPath(url.path), flags)
        guard fd >= 0 else { throw OpenWithFailure.saved }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
            info.st_flags & UInt32(SF_DATALESS) == 0
        else { throw OpenWithFailure.saved }
        if document {
            // Finder aliases are regular files. Do not let a recipient follow one to a different document.
            let fresh = URL(fileURLWithPath: url.path, isDirectory: false)
            guard !directory, info.st_nlink == 1,
                try fresh.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == false
            else { throw OpenWithFailure.saved }
        }
        return FileSignature(info)
    }

    func copiesDirectory(create: Bool) throws -> URL {
        try FileResidency.withoutDownloads {
            if create {
                _ = try Self.signature(support.deletingLastPathComponent(), directory: true)
                if mkdir(support.path, 0o700) != 0 && errno != EEXIST { throw OpenWithFailure.folder }
            }
            _ = try Self.signature(support, directory: true)
            if create && mkdir(folder.path, 0o700) != 0 && errno != EEXIST { throw OpenWithFailure.folder }
            _ = try Self.signature(folder, directory: true)
            var info = stat()
            guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                info.st_uid == geteuid(), info.st_mode & 0o077 == 0
            else { throw OpenWithFailure.folder }
            return folder
        }
    }

    /// A receiver may save by replacing the file or add sidecars long after launch.
    /// There is deliberately no unlink or recursive deletion of published copies.
    private func writeCopy(_ data: Data, format: FileFormat) throws -> Saved {
        guard data.count <= SizePolicy.standard.editorTransform,
            let text = data.withUnsafeBytes(FileCodec.decodeUTF8Content),
            !filename.isEmpty, filename != ".", filename != "..", Self.visible(filename), !filename.contains("/")
        else { throw OpenWithFailure.copy }
        let encoded = try FileCodec.encode(text, format: format)
        try Task.checkCancellation()
        let root = try copiesDirectory(create: true)
        var enumerationFailed = false
        guard
            let entries = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [], options: [.skipsSubdirectoryDescendants],
                errorHandler: { _, _ in
                    enumerationFailed = true
                    return false
                })
        else { throw OpenWithFailure.folder }
        var count = 0
        for _ in entries {
            count += 1
            guard count < Self.maximumFolders else { throw OpenWithFailure.limit }
        }
        guard !enumerationFailed else { throw OpenWithFailure.folder }
        try Task.checkCancellation()
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else { throw OpenWithFailure.folder }
        let file = directory.appendingPathComponent(filename, isDirectory: false)
        do {
            let initial = try Self.signature(directory, directory: true)
            try PrivateFileStore.write(
                encoded, to: file, maximumBytes: Self.maximumBytes,
                beforePublication: {
                    try Task.checkCancellation()
                    let current = try Self.signature(directory, directory: true)
                    guard current.device == initial.device, current.inode == initial.inode else {
                        throw OpenWithFailure.folder
                    }
                }, requireMissing: true)
            return Saved(url: file, identity: try Self.signature(file), digest: WorkspaceStore.fingerprint(encoded))
        } catch {
            // An unpublished, empty folder only. A published file always prevents rmdir.
            _ = rmdir(directory.path)
            throw error
        }
    }

    typealias Discover = @Sendable (URL?, String) -> [OpenWithApplication]

    static func applications(saved: URL?, filename: String) -> [OpenWithApplication] {
        (try? FileResidency.withoutDownloads {
            let urls: [URL]
            if let saved {
                _ = try signature(saved, document: true)
                try FileResidency.requireLocal(saved)
                urls = NSWorkspace.shared.urlsForApplications(toOpen: saved)
            } else {
                let ext = (filename as NSString).pathExtension
                let type = UTType(filenameExtension: ext) ?? .plainText
                urls = NSWorkspace.shared.urlsForApplications(toOpen: type)
            }
            var paths = Set<URL>()
            return urls.prefix(maximumApps).compactMap { url in
                guard !Task.isCancelled, paths.insert(url).inserted else { return nil }
                return try? OpenWithApplication.inspect(url)
            }
        }) ?? []
    }

    func prepare(_ version: Version, for application: OpenWithApplication, discover: Discover) throws -> URL {
        try FileResidency.withoutDownloads {
            try Task.checkCancellation()
            let target: Saved
            switch version {
            case .saved(let saved):
                target = saved
            case .copy(let data, let format):
                guard discover(nil, filename).contains(application) else { throw OpenWithFailure.recipient }
                try Task.checkCancellation()
                target = try writeCopy(data, format: format)
            }
            try Task.checkCancellation()
            // Listing all app installations can be slow. Check bytes after that lookup,
            // then re-inspect only the chosen installation before returning the exact URL.
            guard discover(target.url, filename).contains(application) else { throw OpenWithFailure.recipient }
            try Task.checkCancellation()
            let verified: FileSignature
            do { verified = try target.verify() } catch {
                if case .saved = version { throw OpenWithFailure.saved }
                throw OpenWithFailure.copy
            }
            try Task.checkCancellation()
            guard stillInstalled(application) else { throw OpenWithFailure.recipient }
            guard try Self.signature(target.url, document: true) == verified else {
                if case .saved = version { throw OpenWithFailure.saved }
                throw OpenWithFailure.copy
            }
            try Task.checkCancellation()
            return target.url
        }
    }
}
