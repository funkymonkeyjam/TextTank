// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import TextTankCore

/// Keep the reviewed directory open. A different directory installed at the same path
/// cannot receive a create, including between the final identity check and openat/mkdirat.
final class SiblingDirectory: Sendable {
    private let descriptor: Int32
    let url: URL
    private let source: URL?
    private let sourceIdentity: FileSignature?

    /// Menu tracking must still finish when a provider stops answering. A late
    /// read-only result releases its descriptor without publishing a command.
    static func capture(parent: URL, source: URL?, identity: FileSignature?) -> Result<SiblingDirectory, Error> {
        FileProbePool.shared.value(for: parent, within: 0.08) { folder in
            Result { try SiblingDirectory(parent: folder, source: source, identity: identity) }
        }
            ?? .failure(
                WorkspaceError.invalid(
                    Strings.text("create.timeout", "The folder isn’t responding. Check its availability and try again.")
                ))
    }

    init(parent: URL, source: URL?, identity: FileSignature?) throws {
        url = parent
        self.source = source
        sourceIdentity = identity
        descriptor = try Self.openDirectory(parent)
        try FileResidency.withoutDownloads { try validate() }
    }

    private static func openDirectory(_ parent: URL) throws -> Int32 {
        try PrivateFileStore.validateLocalURL(parent)
        return try FileResidency.withoutDownloads {
            let fd = open(FileResidency.noFollowPath(parent.path), O_SEARCH | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else {
                throw FileOperationFailure(
                    errno, operation: Strings.text("create.inspect", "check folder"), path: parent.path)
            }
            return fd
        }
    }

    deinit { close(descriptor) }

    static var changed: WorkspaceError {
        .invalid(Strings.text("create.changed", "The file or folder changed. Cancel and choose the location again."))
    }

    private func validate() throws {
        let fresh = try Self.openDirectory(url)
        defer { close(fresh) }
        var pinned = stat(), current = stat()
        guard fstat(descriptor, &pinned) == 0, fstat(fresh, &current) == 0,
            current.st_mode & S_IFMT == S_IFDIR, current.st_dev == pinned.st_dev, current.st_ino == pinned.st_ino
        else { throw Self.changed }
        try FileResidency.check(flags: current.st_flags, ubiquitous: false, download: nil)
        if let source {
            guard let sourceIdentity, fstatat(descriptor, source.lastPathComponent, &current, AT_SYMLINK_NOFOLLOW) == 0,
                current.st_mode & S_IFMT == S_IFREG, Int64(current.st_dev) == sourceIdentity.device,
                UInt64(current.st_ino) == sourceIdentity.inode
            else { throw Self.changed }
        }
    }

    func create(_ name: String, folder: Bool, beforeCommit: () throws -> Void = {}) throws -> FileSignature? {
        if let message = DocumentRenameSheet.validationError(name, original: "") {
            throw WorkspaceError.invalid(message)
        }
        // Timing out a read-only preflight is safe. Never time out and retry an
        // openat or mkdirat that may already have committed.
        let result = FileProbePool.shared.value(for: url, within: 2) { [self] _ in
            Result { try FileResidency.withoutDownloads { try validate() } }
        }
        guard let result else { throw Self.changed }
        try result.get()
        try beforeCommit()
        return try FileResidency.withoutDownloads { try createLocally(name, folder: folder) }
    }

    private func createLocally(_ name: String, folder: Bool) throws -> FileSignature? {
        if folder {
            guard mkdirat(descriptor, name, 0o777) == 0 else { throw failure(errno, name: name) }
            return nil
        }
        let fd = openat(descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
        guard fd >= 0 else { throw failure(errno, name: name) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw OutcomeError.createdWithoutIdentity }
        return FileSignature(info)
    }

    enum OutcomeError: Error { case createdWithoutIdentity }

    static var createdButUnavailable: WorkspaceError {
        .invalid(
            Strings.text(
                "create.unavailable",
                "The item was created, but its location could not be verified. Check the folder in Finder."))
    }

    private func failure(_ code: Int32, name: String) -> Error {
        switch code {
        case EEXIST:
            return WorkspaceError.invalid(
                Strings.text("create.exists", "An item with that name already exists. Enter a different name."))
        case EROFS, EACCES, EPERM:
            return WorkspaceError.invalid(
                Strings.text(
                    "create.denied",
                    "You can’t create items in this folder. Check its permissions or choose another folder."))
        default:
            return FileOperationFailure(
                code, operation: Strings.text("create.operation", "create item"),
                path: url.appendingPathComponent(name).path)
        }
    }
}

/// Cancellation and the exclusive-create syscall share one decision. Once a
/// commit starts, the sheet waits for its real result before allowing a retry.
final class SiblingCreation: @unchecked Sendable {
    private enum Phase { case checking, cancelled, committing }
    private let lock = NSLock()
    private var phase = Phase.checking
    @MainActor private(set) static var active: SiblingCreation?

    @MainActor static func begin() throws -> SiblingCreation {
        guard active == nil else { throw FormFailure.busy }
        let operation = SiblingCreation()
        active = operation
        return operation
    }

    @MainActor func finish() {
        if Self.active === self { Self.active = nil }
    }

    func cancelBeforeCommit() -> Bool {
        lock.withLock {
            guard phase != .committing else { return false }
            phase = .cancelled
            return true
        }
    }

    func beginCommit() throws {
        try lock.withLock {
            guard phase == .checking else { throw CancellationError() }
            phase = .committing
        }
    }
}

@MainActor final class SiblingLocation: NSObject {
    let parent: URL
    let source: URL?
    let sourceIdentity: FileSignature?
    var reviewedDirectory: Result<SiblingDirectory, Error>?
    let current: () -> Bool
    let refreshFolder: (URL, Bool) -> Void

    init(
        parent: URL, source: URL? = nil, identity: FileSignature? = nil, current: @escaping () -> Bool,
        refresh: @escaping (URL, Bool) -> Void = { _, _ in }
    ) {
        self.parent = parent
        self.source = source
        sourceIdentity = identity
        self.current = current
        refreshFolder = refresh
    }
}

extension WorkspaceBrowserController {
    static var createTitle: String { Strings.text("create.command", "New File or Folder Here…") }

    func createItem(for target: SiblingLocation? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: Self.createTitle, action: #selector(createBeside(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = target
        item.identifier = NSUserInterfaceItemIdentifier("workspace.createBeside")
        return item
    }

    func siblingTab(_ tab: TabID, in host: WorkspaceWindowController) -> SiblingLocation? {
        guard let document = host.presentation(for: tab)?.document as? TextDocument, document.isOpen,
            !document.hasPendingRelocation, let source = document.diskURL, let identity = document.diskReadIdentity
        else { return nil }
        return SiblingLocation(
            parent: source.deletingLastPathComponent(), source: source, identity: identity,
            current: {
                [weak host, weak document] in
                guard let document, document.isOpen, !document.hasPendingRelocation,
                    host?.presentation(for: tab)?.document === document, document.diskURL == source
                else { return false }
                return document.diskReadIdentity?.device == identity.device
                    && document.diskReadIdentity?.inode == identity.inode
            })
    }

    func siblingFolder(_ node: WorkspaceBrowserNode, trackingMenu: Bool = false) -> SiblingLocation? {
        guard node.entry.directory else { return nil }
        let target = SiblingLocation(
            parent: node.entry.url,
            current: { [weak self, weak node] in
                guard let self, let node else { return false }
                return isShown && outline.row(forItem: node) >= 0
            },
            refresh: { [weak self, weak node] url, folder in
                guard let self, let node, var children = node.children, outline.row(forItem: node) >= 0,
                    !url.lastPathComponent.hasPrefix(".")
                else { return }
                // Patch only the existing cache. An empty cache for a collapsed
                // folder stays unloaded until the user asks to expand it.
                children.removeAll { $0.entry.url.path.utf8.elementsEqual(url.path.utf8) }
                let insertion =
                    children.firstIndex { child in
                        if folder != child.entry.directory { return folder }
                        return child.entry.url.lastPathComponent.localizedStandardCompare(url.lastPathComponent)
                            == .orderedDescending
                    } ?? children.count
                let entry = WorkspaceBrowserEntry(url: url, directory: folder)
                children.insert(WorkspaceBrowserNode(entry), at: insertion)
                if children.count > WorkspaceBrowserStore.defaultListingLimit { children.removeLast() }
                node.children = children
                outline.reloadItem(node, reloadChildren: true)
            })
        // A secondary-click menu can remain open while its folder is moved. Pin
        // only that explicitly clicked directory. Menu validation performs no I/O.
        if trackingMenu {
            target.reviewedDirectory = SiblingDirectory.capture(parent: node.entry.url, source: nil, identity: nil)
        }
        return target
    }

    func siblingTarget(_ item: NSMenuItem) -> SiblingLocation? {
        if let captured = item.representedObject as? SiblingLocation { return captured }
        if isShown, outline.window?.firstResponder === outline {
            return (outline.item(atRow: outline.selectedRow) as? WorkspaceBrowserNode).flatMap { siblingFolder($0) }
        }
        let host = host()
        return host.model.activeTab.flatMap { siblingTab($0.id, in: host) }
    }

    func canCreateBeside(_ item: NSMenuItem) -> Bool {
        let host = host()
        return SiblingCreation.active == nil && EditorServices.current?.reviewingTermination() != true
            && !CompareCommandScope.blocksWorkspace && host.window?.attachedSheet == nil && !host.isMutatingGroups
            && !host.tabCommands.isBusy && !host.tabCommands.isReopening && siblingTarget(item)?.current() == true
    }

    @objc func createBeside(_ sender: NSMenuItem) {
        let host = host()
        guard canCreateBeside(sender), let location = siblingTarget(sender), let window = host.window else { return }
        do {
            let directory = try
                (location.reviewedDirectory
                ?? SiblingDirectory.capture(
                    parent: location.parent, source: location.source, identity: location.sourceIdentity)).get()
            CreateBesideSheet(location: location, directory: directory, host: host).show(in: window)
        } catch { host.showTabMessage(error.localizedDescription) }
    }
}

@MainActor private final class CreateBesideSheet: NSObject, NSTextFieldDelegate {
    private let form = FormPanel(
        title: Strings.text("create.title", "New File or Folder"), identifier: "workspace.createBeside",
        size: NSSize(width: 540, height: 320))
    private var operation: SiblingCreation?
    private let location: SiblingLocation
    private let directory: SiblingDirectory
    private let host: WorkspaceWindowController
    private let kind = NSPopUpButton(frame: .zero, pullsDown: false)
    private lazy var name = form.field(Strings.text("create.name", "Name"), value: "", identifier: "create.name")
    private lazy var submit = form.button(Strings.text("create.apply", "Create"), identifier: "create.apply") {
        [weak self] in self?.apply()
    }

    init(location: SiblingLocation, directory: SiblingDirectory, host: WorkspaceWindowController) {
        self.location = location
        self.directory = directory
        self.host = host
    }

    func show(in parent: NSWindow) {
        form.retainPresentationOwner(self)
        let restore = host.captureReviewFocus()
        form.onClose = { [weak self] in
            if self?.operation?.cancelBeforeCommit() == true { self?.operation?.finish() }
            restore()
        }
        form.shouldCloseWindow = { [weak self] in
            self?.requestCancel()
            return false
        }
        let path = NSTextField(labelWithString: WorkspaceReferencePresentation.singleLine(directory.url.path))
        path.usesSingleLineMode = true
        path.lineBreakMode = .byTruncatingMiddle
        path.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        path.setContentHuggingPriority(.defaultLow, for: .horizontal)
        path.toolTip = path.stringValue
        path.isSelectable = true
        path.setAccessibilityLabel(Strings.text("create.destination", "Destination folder"))
        form.add(path)
        let caption = NSTextField(labelWithString: Strings.text("create.kind", "Kind"))
        kind.addItems(withTitles: [Strings.text("create.file", "File"), Strings.text("create.folder", "Folder")])
        kind.identifier = NSUserInterfaceItemIdentifier("create.kind")
        ControlPresentation.label(caption.stringValue, control: kind, caption: caption)
        let kinds = NSStackView(views: [caption, kind])
        kinds.spacing = 12
        caption.widthAnchor.constraint(equalToConstant: 110).isActive = true
        form.add(kinds)
        name.delegate = self
        name.usesSingleLineMode = true
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        form.add(NSView())
        let cancel = form.button(Strings.text("create.cancel", "Cancel"), identifier: "create.cancel", cancel: true) {
            [weak self] in self?.requestCancel()
        }
        submit.isEnabled = false
        submit.keyEquivalent = "\r"
        form.cycleTab(through: [name, kind, path, cancel, submit])
        form.window.initialFirstResponder = name
        form.show(parent: parent)
    }

    private func requestCancel() {
        if let operation, !operation.cancelBeforeCommit() {
            form.setActionEnabled("create.cancel", false)
            form.showValidation(
                WorkspaceError.invalid(
                    Strings.text("create.finishing", "Creation is finishing. The result will appear here.")))
            return
        }
        operation?.finish()
        form.close()
    }

    func controlTextDidChange(_ notification: Notification) {
        let value = name.stringValue
        let issue = DocumentRenameSheet.validationError(value, original: "")
        submit.isEnabled = issue == nil
        if let issue, !value.isEmpty {
            form.showValidation(WorkspaceError.invalid(issue), field: name)
        } else {
            form.clearValidation()
        }
    }

    private func apply() {
        guard operation == nil, form.acceptsActions, form.commitEditing() else { return }
        let folder = kind.indexOfSelectedItem == 1
        let value = name.stringValue
        do {
            guard location.current(), !CompareCommandScope.blocksWorkspace, !host.isMutatingGroups else {
                throw SiblingDirectory.changed
            }
            if let issue = DocumentRenameSheet.validationError(value, original: "") {
                throw WorkspaceError.invalid(issue)
            }
            let url = directory.url.appendingPathComponent(value, isDirectory: folder)
            guard NSDocumentController.shared.document(for: url) == nil else {
                throw WorkspaceError.invalid(
                    Strings.text("create.open", "An open document already uses this location. Enter a different name."))
            }
            let operation = try SiblingCreation.begin()
            self.operation = operation
            name.isEnabled = false
            kind.isEnabled = false
            submit.isEnabled = false
            form.clearValidation()
            let directory = directory
            Task {
                defer {
                    operation.finish()
                    self.operation = nil
                }
                do {
                    let result = try await Task.detached {
                        try Self.createAndRead(
                            directory: directory, name: value, url: url, folder: folder, operation: operation)
                    }.value
                    guard form.acceptsActions else { return }
                    form.close()
                    location.refreshFolder(url, folder)
                    switch result {
                    case .file(let sample, let date, let expectedURL):
                        do {
                            let read = CapturedFileRead(data: Data(), sample: sample, modificationDate: date)
                            // Child bytes and identity came from the verified empty file on the worker.
                            guard NSDocumentController.shared.document(for: url) == nil,
                                let observed = SourceRangeLink.currentFile(url), observed == sample.readIdentity
                            else { throw SiblingDirectory.createdButUnavailable }
                            _ = try DocumentFactory.openCaptured(read, from: url, expectedDiskURL: expectedURL)
                        } catch {
                            host.showTabMessage(SiblingDirectory.createdButUnavailable.localizedDescription)
                            return
                        }
                    case .unavailable:
                        host.showTabMessage(SiblingDirectory.createdButUnavailable.localizedDescription)
                        return
                    case .folder: break
                    }
                    host.showTabMessage(String(format: Strings.text("create.done", "Created “%@”."), value))
                } catch {
                    guard form.acceptsActions else { return }
                    name.isEnabled = true
                    kind.isEnabled = true
                    submit.isEnabled = true
                    form.setActionEnabled("create.cancel", true)
                    form.showValidation(error, field: name)
                }
            }
        } catch {
            form.showValidation(error, field: name)
        }
    }
    private enum Created: Sendable { case folder, file(FileSample, Date?, URL), unavailable }

    private nonisolated static func createAndRead(
        directory: SiblingDirectory, name: String, url: URL, folder: Bool, operation: SiblingCreation
    ) throws -> Created {
        let identity: FileSignature
        do {
            guard let value = try directory.create(name, folder: folder, beforeCommit: operation.beginCommit) else {
                return .folder
            }
            identity = value
        } catch SiblingDirectory.OutcomeError.createdWithoutIdentity { return .unavailable }
        // A provider can stall after a successful write. Only the optional
        // read is bounded here. A timeout never schedules another create.
        return FileProbePool.shared.value(for: url, within: 2) { item -> Created in
            let read = try FileResidency.withoutDownloads {
                try WorkspaceStore.captureRegularFile(item, maximumBytes: 0)
            }
            guard read.sample.readIdentity == identity else { return .unavailable }
            return .file(
                read.sample, read.modificationDate,
                URL(fileURLWithPath: FileResidency.noFollowPath(item.path), isDirectory: false))
        } ?? .unavailable
    }

}
