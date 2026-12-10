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

    func create(_ name: String, folder: Bool) throws -> FileSignature? {
        try FileResidency.withoutDownloads { try createLocally(name, folder: folder) }
    }

    private func createLocally(_ name: String, folder: Bool) throws -> FileSignature? {
        if let message = DocumentRenameSheet.validationError(name, original: "") {
            throw WorkspaceError.invalid(message)
        }
        try validate()
        if folder {
            guard mkdirat(descriptor, name, 0o777) == 0 else { throw failure(errno, name: name) }
            return nil
        }
        let fd = openat(descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
        guard fd >= 0 else { throw failure(errno, name: name) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.createdButUnavailable }
        return FileSignature(info)
    }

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

@MainActor final class SiblingLocation: NSObject {
    let parent: URL
    let source: URL?
    let sourceIdentity: FileSignature?
    var reviewedDirectory: Result<SiblingDirectory, Error>?
    let current: () -> Bool
    let refreshFolder: () -> Void

    init(
        parent: URL, source: URL? = nil, identity: FileSignature? = nil, current: @escaping () -> Bool,
        refresh: @escaping () -> Void = {}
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
            refresh: { [weak self, weak node] in
                guard let self, let node, outline.row(forItem: node) >= 0 else { return }
                node.children = nil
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
        return !CompareCommandScope.blocksWorkspace && host.window?.attachedSheet == nil && !host.isMutatingGroups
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
        form.onClose = host.captureReviewFocus()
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
            [weak self] in self?.form.close()
        }
        submit.isEnabled = false
        submit.keyEquivalent = "\r"
        form.cycleTab(through: [name, kind, path, cancel, submit])
        form.window.initialFirstResponder = name
        form.show(parent: parent)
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
        guard form.acceptsActions, form.commitEditing() else { return }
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
            let created = try directory.create(value, folder: folder)
            form.close()
            location.refreshFolder()
            if let created {
                do {
                    let read = try FileResidency.withoutDownloads {
                        try WorkspaceStore.captureRegularFile(url, maximumBytes: 0)
                    }
                    guard read.sample.readIdentity == created else { throw SiblingDirectory.createdButUnavailable }
                    _ = try DocumentFactory.openCaptured(
                        read, from: url, expectedDiskURL: TextDocument.canonicalDiskURL(url))
                } catch {
                    host.showTabMessage(SiblingDirectory.createdButUnavailable.localizedDescription)
                    return
                }
            }
            host.showTabMessage(String(format: Strings.text("create.done", "Created “%@”."), value))
        } catch {
            form.showValidation(error, field: name)
        }
    }
}
