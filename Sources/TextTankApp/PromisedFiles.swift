// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import TextTankCore

/// DS-92, DS-97. No received path becomes a document URL. Keep the private directory descriptor
/// across the asynchronous handoff and read only one direct child, never a link or a provider URL.
final class PromisedFolder: Sendable {
    let url: URL
    private let descriptor: Int32

    init() throws {
        let root = FileManager.default.temporaryDirectory
        let path = FileResidency.noFollowPath(root.path) + "/TextTank-Receive-" + UUID().uuidString
        guard mkdir(path, 0o700) == 0 else { throw PromisedCopy.Failure.transfer }
        let fd = open(path, O_DIRECTORY | O_CLOEXEC | O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else {
            rmdir(path)
            throw PromisedCopy.Failure.transfer
        }
        descriptor = fd
        url = URL(fileURLWithPath: path, isDirectory: true)
    }

    deinit { close(descriptor) }

    private func intact() -> Bool {
        var held = stat(), named = stat()
        return fstat(descriptor, &held) == 0 && lstat(url.path, &named) == 0
            && held.st_dev == named.st_dev && held.st_ino == named.st_ino
            && held.st_uid == geteuid() && held.st_mode & 0o077 == 0
    }

    // Never enumerate or remove other children. A failed or interrupted transfer can leave
    // residue under the system temporary directory. rmdir succeeds only for an empty folder.
    func retire() {
        if intact() { rmdir(url.path) }
    }

    func receive(_ file: URL) throws -> PromisedCopy {
        let name = file.lastPathComponent
        guard intact(), file.isFileURL, file.host?.isEmpty != false, !name.isEmpty, name != ".", name != "..",
            !name.contains("/"), !name.utf8.contains(0), file.query == nil, file.fragment == nil,
            FileResidency.noFollowPath(file.path).utf8.elementsEqual((url.path + "/" + name).utf8)
        else { throw PromisedCopy.Failure.transfer }
        return try FileResidency.withoutDownloads {
            let fd = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw PromisedCopy.Failure.transfer }
            defer { close(fd) }
            var before = stat(), after = stat(), entry = stat()
            guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
                before.st_nlink == 1, before.st_uid == geteuid(), before.st_flags & UInt32(SF_DATALESS) == 0
            else { throw PromisedCopy.Failure.transfer }
            // Retire only the exact regular file supplied by a completed callback. Never
            // unlink a replacement, a hard link, a symlink or an unrelated directory entry.
            defer {
                var current = stat()
                if intact(), fstatat(descriptor, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                    FileSignature(current) == FileSignature(before), current.st_nlink == 1
                {
                    unlinkat(descriptor, name, 0)
                }
            }
            guard before.st_size >= 0, before.st_size <= PromisedCopy.limit else { throw PromisedCopy.Failure.size }
            var data = Data(count: Int(before.st_size))
            try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                var index = 0
                while index < buffer.count {
                    let count = Darwin.read(fd, buffer.baseAddress!.advanced(by: index), buffer.count - index)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw PromisedCopy.Failure.transfer }
                    index += count
                }
            }
            guard intact(), fstat(fd, &after) == 0, FileSignature(before) == FileSignature(after),
                fstatat(descriptor, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                FileSignature(entry) == FileSignature(after)
            else { throw PromisedCopy.Failure.transfer }
            return try PromisedCopy(data, name: name)
        }
    }
}

struct PromisedCopy: Sendable {
    static let limit = 1024 * 1024
    let text: String
    let format: FileFormat
    let name: String

    enum Failure: LocalizedError {
        case transfer, size, encoding, timeout, changed
        var errorDescription: String? {
            switch self {
            case .transfer:
                return Strings.text(
                    "receive.error",
                    "Couldn’t read a complete local file. Save one attachment in Finder and choose File → Document → Open as Copy."
                )
            case .size:
                return Strings.text(
                    "receive.size", "The file exceeds 1 MiB. Save the attachment in Finder and use File → Open.")
            case .encoding:
                return Strings.text(
                    "receive.encoding",
                    "Choose UTF-8 text or UTF-16 text with a byte-order mark, without null characters.")
            case .timeout:
                return Strings.text(
                    "receive.timeout",
                    "The file didn’t arrive in time. Save it in Finder and choose File → Document → Open as Copy.")
            case .changed: return Strings.text("receive.changed", "The workspace changed. Try opening the copy again.")
            }
        }
    }

    init(_ bytes: Data, name: String) throws {
        guard bytes.count <= Self.limit else { throw Failure.size }
        guard let value = try? FileCodec.decode(bytes), !value.text.utf8.contains(0),
            (try? FileCodec.encode(value.text, format: value.format)) == bytes
        else { throw Failure.encoding }
        text = value.text
        format = value.format
        let forbidden = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "/:"))
        self.name =
            name.isEmpty || name.utf8.count > 180 || !OpenWithFiles.visible(name)
                || name.unicodeScalars.contains(where: forbidden.contains)
            ? Strings.text("receive.attachment", "Attachment") : name
    }

    static func read(_ file: URL) throws -> Self {
        try FileResidency.withoutDownloads {
            let identity = try OpenWithFiles.signature(file, document: true)
            guard identity.size <= limit else { throw Failure.size }
            try FileResidency.requireLocal(file)
            let read = try WorkspaceStore.captureRegularFile(file, maximumBytes: limit)
            guard read.sample.readIdentity == identity else { throw Failure.transfer }
            if !identity.isSettled(at: WorkspaceStore.currentSecond()) {
                let again = try WorkspaceStore.captureRegularFile(file, maximumBytes: limit)
                guard again.sample.readIdentity == identity, again.data == read.data else { throw Failure.transfer }
            }
            guard try OpenWithFiles.signature(file, document: true) == identity else { throw Failure.transfer }
            return try Self(read.data, name: file.lastPathComponent)
        }
    }

    @MainActor func publish() throws -> TextDocument {
        try TextDocument.openReceivedCopy(
            text: text, format: format, name: Strings.text("receive.copy", "Copy of ") + name)
    }
}

/// DS-42, DS-70–74, DS-105–107. Start receipt during the drop, then leave the destination mounted
/// until AppKit exits its drag loop. Only a deliberate Open Copy creates a new document.
@MainActor final class PromisedFiles {
    static let types = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    private(set) static var active: PromisedFiles?
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "TextTank.Receive"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()
    static func cancelPending() { active?.form.close() }

    static func available(in host: WorkspaceWindowController) -> Bool {
        active == nil && host.acceptsDocumentCreation && !host.hasAttachedSheet && !host.tabCommands.isBusy
            && !host.tabCommands.isReopening && !host.tabCommands.isTerminating && NSApp.modalWindow == nil
            && !TextDocument.quitIsCertain && EditorServices.current?.reviewingTermination() != true
            && (NSDocumentController.shared as? TextDocumentController)?.isReviewingOpenDocuments != true
            && !CompareCommandScope.blocksWorkspace && EditorServices.current?.macros?.recordingStatus != .recording
            && (host.window?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true
    }

    static func accepts(_ board: NSPasteboard, in host: WorkspaceWindowController) -> Bool {
        available(in: host) && board.pasteboardItems?.count == 1
    }

    static func receive(_ board: NSPasteboard, in host: WorkspaceWindowController, group: GroupSlot) -> Bool {
        guard accepts(board, in: host),
            let receivers = board.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil)
                as? [NSFilePromiseReceiver],
            receivers.count == 1, let receiver = receivers.first, receiver.fileTypes.count == 1
        else { return false }
        return start(in: host, group: group, names: { receiver.fileNames }) { folder, queue, callback in
            receiver.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue, reader: callback)
        }
    }

    typealias Receive = (URL, OperationQueue, @escaping @Sendable (URL, Error?) -> Void) -> Void
    static func start(
        in host: WorkspaceWindowController, group: GroupSlot, names: @escaping @MainActor @Sendable () -> [String],
        receive: Receive
    ) -> Bool {
        guard available(in: host) else { return false }
        guard let folder = try? PromisedFolder() else {
            host.showTabMessage(PromisedCopy.Failure.transfer.localizedDescription)
            return false
        }
        let operation = PromisedFiles(host, group: group)
        operation.folder = folder
        receive(folder.url, queue) { [weak operation] file, error in
            let result = Result {
                guard error == nil else { throw PromisedCopy.Failure.transfer }
                return try folder.receive(file)
            }
            folder.retire()
            Task { @MainActor [weak operation] in
                guard let operation, Self.active === operation else { return }
                // fileTypes counts unique types for some legacy sources. Only after calling
                // in the promise do we know how many files the receiver is actually writing.
                if case .success = result {
                    let promised = names()
                    guard promised.count == 1, promised.first == file.lastPathComponent else {
                        operation.finish(.failure(PromisedCopy.Failure.transfer))
                        return
                    }
                }
                operation.finish(result)
            }
        }
        return true
    }

    static func open(_ file: URL, in host: WorkspaceWindowController) {
        guard available(in: host) else { return }
        let operation = PromisedFiles(host, group: host.model.focusedGroup)
        queue.addOperation { [weak operation] in
            let result = Result { try PromisedCopy.read(file) }
            Task { @MainActor [weak operation] in operation?.finish(result) }
        }
    }

    private weak var host: WorkspaceWindowController?
    private weak var surface: EditorGroupSurface?
    private let group: GroupSlot
    private var folder: PromisedFolder?
    private var deadline: Task<Void, Never>?
    private var finished = false
    private var copy: PromisedCopy?
    let form = FormPanel(
        title: Strings.text("receive.title", "Open as Copy"), identifier: "receive.copy",
        size: NSSize(width: 480, height: 232))
    let status = NSTextField(wrappingLabelWithString: Strings.text("receive.wait", "Waiting for the file…"))
    let progress = NSProgressIndicator()

    private init(_ host: WorkspaceWindowController, group: GroupSlot) {
        self.host = host
        self.group = group
        surface = host.groupSurfaces[group]
        Self.active = self
        form.add(status)
        progress.style = .bar
        progress.isIndeterminate = true
        progress.setAccessibilityLabel(Strings.text("receive.loading", "Receiving a text file"))
        form.add(progress)
        form.note(
            Strings.text(
                "receive.note",
                "Open one local text file up to 1 MiB. The copy stays in a new unsaved tab with normal recovery. Choose Save to keep it in a folder. The original stays unchanged."
            ))
        let cancel = form.button(Strings.text("form.cancel", "Cancel"), identifier: "receive.cancel", cancel: true) {
            [weak self] in self?.form.close()
        }
        let open = form.button(Strings.text("receive.open", "Open Copy"), identifier: "receive.open") { [weak self] in
            self?.publish()
        }
        open.isEnabled = false
        form.cycleTab(through: [cancel, open])
        form.window.initialFirstResponder = cancel
        let restoreFocus = host.captureReviewFocus()
        form.onClose = { [weak self, weak host] in
            guard let self else { return }
            deadline?.cancel()
            if let folder { Self.queue.addOperation { folder.retire() } }
            if Self.active === self {
                Self.active = nil
                if let host, Self.available(in: host), host.window?.isVisible == true { restoreFocus() }
            }
        }
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            self?.finish(.failure(PromisedCopy.Failure.timeout))
        }
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            Task { @MainActor in self?.show() }
        }
    }

    private func show() {
        guard Self.active === self, let host, let window = host.window, window.isVisible,
            window.attachedSheet == nil, NSApp.modalWindow == nil,
            host.acceptsDocumentCreation, !host.tabCommands.isTerminating, !TextDocument.quitIsCertain
        else {
            form.close()
            return
        }
        form.show(parent: window)
        if !finished && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { progress.startAnimation(nil) }
        Announce.say(status.stringValue, from: form.window)
    }

    private func finish(_ result: Result<PromisedCopy, Error>) {
        guard Self.active === self, !finished else { return }
        deadline?.cancel()
        finished = true
        progress.stopAnimation(nil)
        progress.isHidden = true
        switch result {
        case .success(let snapshot):
            copy = snapshot
            status.stringValue = String(
                format: Strings.text("receive.ready", "Ready to open a copy of “%@”."), snapshot.name)
            form.setActionEnabled("receive.open", true)
        case .failure(let error):
            status.stringValue = ((error as? PromisedCopy.Failure) ?? .transfer).localizedDescription
            if let folder { Self.queue.addOperation { folder.retire() } }
        }
        if form.window.isVisible { Announce.say(status.stringValue, from: form.window) }
    }

    private func publish() {
        guard Self.active === self, let copy, let host, form.window.sheetParent === host.window else { return }
        form.close()
        guard Self.available(in: host), host.window?.isVisible == true, let surface,
            host.groupSurfaces[group] === surface
        else {
            host.showTabMessage(PromisedCopy.Failure.changed.localizedDescription)
            return
        }
        host.focusGroup(group)
        guard Self.available(in: host), host.model.focusedGroup == group else {
            host.showTabMessage(PromisedCopy.Failure.changed.localizedDescription)
            return
        }
        do {
            _ = try copy.publish()
            host.showTabMessage(Strings.text("receive.saved", "Unsaved copy. Choose Save to keep it in a folder."))
        } catch { host.showTabMessage(PromisedCopy.Failure.transfer.localizedDescription) }
    }
}

extension AppDelegate {
    var canOpenAsCopy: Bool {
        canManageWorkspaces && PromisedFiles.available(in: WorkspaceWindowController.current)
    }

    @objc func openAsCopy(_ sender: Any?) {
        guard canOpenAsCopy else { return }
        let host = WorkspaceWindowController.current
        guard let parent = host.window else { return }
        if !parent.isVisible { parent.makeKeyAndOrderFront(nil) }
        let picker = NSOpenPanel()
        picker.canDownloadUbiquitousContents = false
        picker.canResolveUbiquitousConflicts = false
        picker.resolvesAliases = false
        picker.allowsMultipleSelection = false
        picker.canChooseDirectories = false
        picker.prompt = Strings.text("receive.review", "Review Copy")
        picker.message = Strings.text(
            "receive.choose", "Choose a local text file up to 1 MiB. The copy opens as an unsaved tab.")
        picker.beginSheetModal(for: parent) { [weak host, weak parent] result in
            guard result == .OK, let file = picker.url, let host, let parent, host.window === parent else { return }
            PromisedFiles.open(file, in: host)
        }
    }
}
