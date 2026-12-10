// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

// DS-42, DS-52, DS-73, DS-90, DS-97, DS-100, DS-107. Observation never writes to disk.
extension DocumentLocationTarget {
    private nonisolated static func locationIdentity(_ url: URL) throws -> FileSignature {
        let fd = open(FileResidency.noFollowPath(url.path), O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw WorkspaceError.invalid("Choose a regular file.")
        }
        return FileSignature(info)
    }

    /// Bound the main-thread wait, including for a disconnected provider. Only a positive
    /// answer admits an action. Timed-out workers share the existing per-volume ceiling.
    private nonisolated static func probe<Value: Sendable>(
        _ url: URL, _ read: @escaping @Sendable (URL) throws -> Value
    ) -> Value? {
        FileProbePool.shared.value(for: url, within: 0.08) { file in
            try FileResidency.withoutDownloads { try read(file) }
        }
    }

    private var stillMissing: Bool {
        guard isCurrent else { return false }
        return Self.probe(source) { url in
            do {
                _ = try Self.locationIdentity(url)
                return false
            } catch { return error.isFileNotFound }
        } == true
    }

    func checkFile() {
        guard !document.checkingFileLocation, let digest = document.originalDiskFingerprint else { return }
        let url = source
        document.checkingFileLocation = true
        let work = Task.detached(priority: .userInitiated) {
            do {
                return try FileResidency.withoutDownloads { () -> TextDocument.DiskState in
                    let identity = try Self.locationIdentity(url)
                    try FileResidency.requireLocal(url)
                    let sample = try WorkspaceStore.readChunks(
                        of: url, maximumBytes: Int(clamping: identity.size), matching: identity,
                        isCancelled: { Task.isCancelled }, consume: { _ in })
                    return sample.digest == digest ? .unchanged : .changed
                }
            } catch  where error.isFileNotFound { return .missing }
        }
        let status = StatusOperationCenter.shared.begin(
            "Checking the saved file", in: document.editor, cancelLabel: "Cancel checking the file"
        ) { work.cancel() }
        Task { @MainActor in
            let result = await work.result
            document.checkingFileLocation = false
            StatusOperationCenter.shared.end(status)
            guard !work.isCancelled, isCurrent, document.originalDiskFingerprint == digest,
                !pane.host.hasAttachedSheet, pane.workspaceOwnsCommandFocus, let window = pane.hostWindow
            else { return }
            do {
                let state = try result.get()
                if state == .missing {
                    reviewMissingFile()
                } else {
                    let text = state.alertText
                    let alert = TTAlert()
                    alert.messageText = text.title
                    alert.informativeText = text.detail
                    alert.beginSheetModal(for: window)
                }
            } catch { pane.showTransientStatus(error.localizedDescription) }
        }
    }

    func reviewMissingFile() {
        guard let window = pane.hostWindow, window.attachedSheet == nil, stillMissing else {
            document.externalFile.check(prioritized: true)
            return
        }
        let alert = TTAlert()
        alert.messageText = "Can’t find “\(original.lastPathComponent)”"
        alert.informativeText =
            "The file may have moved or its volume may be disconnected. Your edits are here. Save recreates the file at its original location."
        alert.addButton(withTitle: "Keep Editing", role: .cancel)
        alert.addButton(withTitle: "Locate…")
        alert.addButton(withTitle: "Save Copy…")
        alert.beginSheetModal(for: window) { response in
            guard isCurrent else { return }
            switch response {
            case .alertSecondButtonReturn: chooseLocation(in: window)
            case .alertThirdButtonReturn: saveMissingCopy(in: window)
            default: break
            }
        }
    }

    private func chooseLocation(in window: NSWindow) {
        let panel = NSOpenPanel()
        panel.canDownloadUbiquitousContents = false
        panel.resolvesAliases = false
        panel.prompt = "Locate"
        panel.message = "Choose the file with the last saved contents of “\(original.lastPathComponent)”."
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            locate(at: url)
        }
    }

    private func saveMissingCopy(in window: NSWindow) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = document.suggestedCopyName
        panel.prompt = "Save Copy"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url, isCurrent else { return }
            saveCopy(to: url)
        }
    }

    private struct CopyDestination: Equatable, Sendable {
        let parentDevice: dev_t
        let parentInode: ino_t
        let entry: PreparedFileIdentity
    }

    func saveCopy(to url: URL) {
        let pinned = source, opened = original
        let readDestination: @Sendable (URL) throws -> CopyDestination = { selected in
            try WorkspaceStore.validateLocalURL(selected)
            let directory = try PrivateFileStore.directoryDescriptor(for: selected)
            defer { close(directory) }
            var info = stat()
            guard fstat(directory, &info) == 0 else { throw PrivateFileError.unsafeLocation }
            let entry = try PreparedFileIdentity.inspect(directory, selected.lastPathComponent)
            let destination = TextDocument.canonicalDiskURL(selected)
            let sensitive = fpathconf(directory, _PC_CASE_SENSITIVE) == 1
            for reserved in [pinned, TextDocument.canonicalDiskURL(opened)] {
                let same =
                    sensitive
                    ? destination.path == reserved.path
                    : destination.path.caseInsensitiveCompare(reserved.path) == .orderedSame
                if same { throw PrivateFileError.unsafeLocation }
            }
            return CopyDestination(parentDevice: info.st_dev, parentInode: info.st_ino, entry: entry)
        }
        guard stillMissing, let expected = Self.probe(url, readDestination) else {
            pane.showTransientStatus("Check the original location and choose a different path for the copy.")
            return
        }
        document.prepareAndSave(
            to: url, ofType: document.fileType ?? TextDocument.plainTextType, for: .saveToOperation,
            preserveWhitespace: true, stageNewCopy: expected.entry == .missing,
            validateCopy: {
                guard stillMissing, Self.probe(url, readDestination) == expected else {
                    throw WorkspaceError.invalid(
                        "The file location changed while preparing the copy. Check it and try again.")
                }
            }
        ) { error in if let error { pane.showTransientStatus(error.localizedDescription) } }
    }

    func locate(at selected: URL) {
        guard !document.checkingFileLocation, stillMissing, let fingerprint = document.originalDiskFingerprint,
            let previous = document.diskReadIdentity
        else { return }
        let destination = URL(fileURLWithPath: FileResidency.noFollowPath(selected.path), isDirectory: false)
        document.checkingFileLocation = true
        let work = Task.detached(priority: .userInitiated) {
            try FileResidency.withoutDownloads {
                try WorkspaceStore.validateLocalURL(selected)
                try FileResidency.requireLocal(destination)
                let limit = Int(clamping: previous.size)
                let identity = try Self.locationIdentity(destination)
                guard identity.size == previous.size,
                    try WorkspaceStore.readChunks(
                        of: destination, maximumBytes: limit, matching: identity, isCancelled: { Task.isCancelled },
                        consume: { _ in }
                    ).digest == fingerprint
                else { throw WorkspaceError.invalid("Choose the file that matches the last saved contents.") }
                return identity
            }
        }
        let status = StatusOperationCenter.shared.begin(
            "Checking the located file", in: document.editor, cancelLabel: "Cancel locating the file"
        ) { work.cancel() }
        Task { @MainActor in
            defer {
                document.checkingFileLocation = false
                StatusOperationCenter.shared.end(status)
            }
            let result = await work.result
            guard !work.isCancelled, isCurrent, pane.workspaceOwnsCommandFocus, !pane.host.hasAttachedSheet,
                document.originalDiskFingerprint == fingerprint, document.diskReadIdentity == previous
            else { return }
            do {
                let identity = try result.get()
                guard stillMissing,
                    Self.probe(destination, { try Self.locationIdentity($0) }) == identity
                else { throw WorkspaceError.invalid("The file or its original location changed. Check again.") }
                let others =
                    NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }
                    + pane.host.presentations.compactMap { $0.document as? TextDocument }
                guard
                    !others.contains(where: {
                        $0 !== document
                            && ($0.diskURL == destination
                                || ($0.diskReadIdentity?.device == identity.device
                                    && $0.diskReadIdentity?.inode == identity.inode))
                    })
                else { throw WorkspaceError.invalid("Another open document uses that file.") }
                document.adoptVerifiedLocation(
                    destination, identity: identity, original: original, previousDiskURL: source)
            } catch {
                pane.showTransientStatus(error.localizedDescription)
            }
        }
    }
}
