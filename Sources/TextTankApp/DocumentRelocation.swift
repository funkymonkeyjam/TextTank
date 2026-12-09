// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import TextTankCore

/// DS-52, DS-90, DS-97, DS-100. Only the saved file moves. The caller keeps the
/// document open and adopts the result even if cancellation arrives after commit.
/// The coordinator has one worker. Only cancel() crosses threads, as Foundation permits.
final class DocumentRelocation: @unchecked Sendable {
    private let coordinator: NSFileCoordinator
    private let opened: URL?
    private let source: URL
    private let destination: URL
    private let identity: FileSignature
    private let digest: String
    private let forceCopy: Bool
    private enum Phase { case ready, running, cancelled, committing }
    private let lock = NSLock()
    private var phase = Phase.ready

    @MainActor init(
        document: TextDocument, source: URL, destination: URL, identity: FileSignature, digest: String,
        forceCopy: Bool = false
    ) {
        coordinator = NSFileCoordinator(filePresenter: document)
        opened = document.fileURL
        self.source = source
        self.destination = destination
        self.identity = identity
        self.digest = digest
        self.forceCopy = forceCopy
    }

    func cancel() {
        let stop = lock.withLock {
            guard phase == .ready || phase == .running else { return false }
            phase = .cancelled
            return true
        }
        if stop { coordinator.cancel() }
    }

    private var cancelled: Bool { lock.withLock { phase == .cancelled } }

    func run() async throws -> FileSignature {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try self.coordinate() })
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func coordinate() throws -> FileSignature {
        try lock.withLock {
            guard phase == .ready else { throw CancellationError() }
            phase = .running
        }
        try WorkspaceStore.validateLocalURL(source)
        try WorkspaceStore.validateLocalURL(destination)
        guard source.path != destination.path else { throw Failure.collision }
        guard matchesOpenedFile() else { throw Failure.changed }
        guard WorkspaceQuickLook.probe(source) != nil else { throw Failure.unavailable }
        if cancelled { throw CancellationError() }

        // A replacement intent could ask another open document to accommodate deletion.
        // We never replace an existing item. The final system call enforces exclusion.
        var outcome: Result<FileSignature, Error>?
        var error: NSError?
        coordinator.coordinate(
            writingItemAt: source, options: .forMoving, writingItemAt: destination, options: [], error: &error
        ) { from, to in
            outcome = Result {
                guard from.path == self.source.path, to.path == self.destination.path else { throw Failure.changed }
                return try FileResidency.withoutDownloads { try self.relocate() }
            }
        }
        if cancelled { throw CancellationError() }
        if let outcome { return try outcome.get() }
        if let error { throw error }
        throw Failure.unavailable
    }

    private func matchesOpenedFile() -> Bool {
        var info = stat()
        guard let opened, opened.isFileURL, lstat(opened.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            return false
        }
        return Int64(info.st_dev) == identity.device && info.st_ino == identity.inode
    }

    private func directory(for url: URL) throws -> Int32 {
        let fd = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.io(errno) }
        return fd
    }

    private func relocate() throws -> FileSignature {
        let from = try directory(for: source)
        defer { close(from) }
        let to = try directory(for: destination)
        defer { close(to) }
        let old = source.lastPathComponent, new = destination.lastPathComponent
        var original = stat()
        guard fstatat(from, old, &original, AT_SYMLINK_NOFOLLOW) == 0, original.st_mode & S_IFMT == S_IFREG,
            Int64(original.st_dev) == identity.device, original.st_ino == identity.inode,
            original.st_size == identity.size
        else { throw Failure.changed }
        let fresh = FileSignature(original)
        guard WorkspaceQuickLook.probe(source) != nil else { throw Failure.unavailable }
        // On a case-insensitive volume two spellings can denote a single directory
        // entry. Never treat a second hard link as an alternate spelling.
        var existing = stat()
        let present = fstatat(to, new, &existing, AT_SYMLINK_NOFOLLOW) == 0
        if present {
            guard source.deletingLastPathComponent() == destination.deletingLastPathComponent(),
                old.caseInsensitiveCompare(new) == .orderedSame, fpathconf(from, _PC_CASE_SENSITIVE) == 0,
                existing.st_nlink == 1, FileSignature(existing) == fresh
            else { throw Failure.collision }
        } else if errno != ENOENT {
            throw Failure.io(errno)
        }

        var folder = stat()
        guard fstat(to, &folder) == 0 else { throw Failure.io(errno) }
        if folder.st_dev != original.st_dev || forceCopy {
            guard !present else { throw Failure.collision }
            return try copyAcrossVolumes(from: from, to: to, fresh: fresh)
        }

        try checkBytes(source, matching: fresh)
        try beginCommit(from: from, to: to, fresh: fresh)
        let flags = UInt32(RENAME_NOFOLLOW_ANY | (present ? 0 : RENAME_EXCL))
        guard renameatx_np(from, old, to, new, flags) == 0 else { throw Failure.io(errno) }
        coordinator.item(at: source, didMoveTo: destination)
        // A rename preserves device and inode. A subsequent observer error cannot
        // turn a successful rename into a failure with a stale document URL.
        return fresh
    }

    private func checkBytes(_ url: URL, matching signature: FileSignature, copyingTo file: Int32? = nil) throws {
        let sample = try WorkspaceStore.readChunks(
            of: url, maximumBytes: Int(signature.size), matching: signature, isCancelled: { self.cancelled }
        ) { chunk in
            guard let file, let base = chunk.baseAddress else { return }
            var offset = 0
            while offset < chunk.count {
                let count = Darwin.write(file, base.advanced(by: offset), chunk.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Failure.io(count == 0 ? EIO : errno) }
                offset += count
            }
        }
        guard sample.digest == digest else { throw Failure.changed }
    }

    private func stillOriginal(_ from: Int32, _ fresh: FileSignature) -> Bool {
        var file = stat()
        return matchesOpenedFile() && fstatat(from, source.lastPathComponent, &file, AT_SYMLINK_NOFOLLOW) == 0
            && FileSignature(file) == fresh
    }

    private func stillDestination(_ to: Int32) -> Bool {
        guard let current = try? directory(for: destination) else { return false }
        defer { close(current) }
        var expected = stat(), actual = stat()
        return fstat(to, &expected) == 0 && fstat(current, &actual) == 0
            && expected.st_dev == actual.st_dev && expected.st_ino == actual.st_ino
    }

    private func beginCommit(from: Int32, to: Int32, fresh: FileSignature) throws {
        coordinator.item(at: source, willMoveTo: destination)
        guard stillOriginal(from, fresh), stillDestination(to) else { throw Failure.changed }
        try lock.withLock {
            guard phase == .running else { throw CancellationError() }
            phase = .committing
        }
    }

    /// A different device cannot participate in an atomic rename. Copy only saved
    /// bytes into an exclusive private folder beside the target. Publish only a
    /// verified copy, and never roll back by deleting a published file.
    private func copyAcrossVolumes(from: Int32, to: Int32, fresh: FileSignature) throws -> FileSignature {
        let input = openat(from, source.lastPathComponent, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw Failure.io(errno) }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, FileSignature(info) == fresh else { throw Failure.changed }
        let name = ".texttank-move-" + UUID().uuidString
        guard mkdirat(to, name, 0o700) == 0 else { throw Failure.io(errno) }
        defer { unlinkat(to, name, AT_REMOVEDIR) }
        let folder = openat(to, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw Failure.io(errno) }
        defer { close(folder) }
        var stage = stat()
        guard fstat(folder, &stage) == 0, stage.st_uid == geteuid(), stage.st_mode & 0o077 == 0 else {
            throw Failure.io(EACCES)
        }
        let output = openat(folder, "copy", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Failure.io(errno) }
        defer {
            var own = stat(), entry = stat()
            if fstat(output, &own) == 0, fstatat(folder, "copy", &entry, AT_SYMLINK_NOFOLLOW) == 0,
                own.st_dev == entry.st_dev, own.st_ino == entry.st_ino
            {
                unlinkat(folder, "copy", 0)
            }
            close(output)
        }
        try checkBytes(source, matching: fresh, copyingTo: output)
        guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0,
            PrivateFileStore.flushToStorage(output) == 0, fstat(output, &stage) == 0
        else { throw Failure.io(errno) }
        guard stage.st_size == fresh.size, stage.st_nlink == 1 else { throw Failure.changed }
        let staged = destination.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent("copy", isDirectory: false)
        try checkBytes(staged, matching: FileSignature(stage))
        guard fstatat(folder, "copy", &info, AT_SYMLINK_NOFOLLOW) == 0, FileSignature(info) == FileSignature(stage)
        else { throw Failure.changed }
        try beginCommit(from: from, to: to, fresh: fresh)
        let new = destination.lastPathComponent
        guard renameatx_np(folder, "copy", to, new, UInt32(RENAME_NOFOLLOW_ANY | RENAME_EXCL)) == 0 else {
            throw Failure.io(errno)
        }

        // Directory durability and both paths matter even after a verified copy.
        // No error after publication should suggest the target is still empty.
        guard PrivateFileStore.flushToStorage(to) == 0, stillDestination(to),
            fstatat(to, new, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == stage.st_dev,
            info.st_ino == stage.st_ino, info.st_size == stage.st_size,
            info.st_mtimespec.tv_sec == stage.st_mtimespec.tv_sec,
            info.st_mtimespec.tv_nsec == stage.st_mtimespec.tv_nsec,
            stillOriginal(from, fresh), unlinkat(from, source.lastPathComponent, 0) == 0
        else { throw Failure.partial(destination) }
        coordinator.item(at: source, didMoveTo: destination)
        return FileSignature(info)
    }

    private enum Failure: LocalizedError {
        case collision, changed, unavailable, io(Int32), partial(URL)
        var errorDescription: String? {
            switch self {
            case .collision, .io(EEXIST):
                return "That name is already in use. Choose another name or folder."
            case .changed:
                return "The saved file or its location changed. Check the file in Finder and try again."
            case .unavailable:
                return "TextTank needs a readable local file. Check its location and download it in Finder if needed."
            case .partial(let url):
                return "TextTank kept the original. Check the copy at “\(url.path)” in Finder before trying again."
            case .io(EXDEV):
                return "The file is still in its original folder. Choose a folder on the same volume."
            case .io(EACCES), .io(EPERM), .io(EROFS):
                return "The file stayed in place. Check the file and folder permissions in Finder."
            case .io(ENAMETOOLONG):
                return "That name is too long. Enter a shorter name."
            case .io:
                return "The file stayed in place. Check that both folders are available and try again."
            }
        }
    }
}
