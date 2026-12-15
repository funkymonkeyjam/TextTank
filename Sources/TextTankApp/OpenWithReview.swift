// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension EditorWindowController {
    fileprivate var openWithSourceAvailable: Bool {
        isActiveTab && isPresented && !isRetired && !statusClosed && EditorLifetime.isOpen(activeEditor)
            && !host.isMutatingGroups && !host.tabCommands.isBusy && !host.tabCommands.isReopening
            && !host.tabCommands.isTerminating && !CompareCommandScope.blocksWorkspace
            && (document as? TextDocument)?.canBeginFileOperation == true
            && EditorServices.current?.macros?.recordingStatus != .recording
            && (activeEditor.rotorTextView as? NSTextInputClient)?.hasMarkedText() != true
    }

    var canOpenWith: Bool {
        guard workspaceOwnsCommandFocus, openWithSourceAvailable, let source = document as? TextDocument else {
            return false
        }
        return source.editor.byteLength <= SizePolicy.standard.editorTransform || OpenWithReview.saved(source) != nil
    }

    @objc func openWith(_ sender: Any?) {
        beginOpenWith(
            support: AppStorage.supportDirectory, discover: { OpenWithFiles.applications(saved: $0, filename: $1) },
            reveal: { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: $0.path) }
        ) { file, application, completion in
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.allowsRunningApplicationSubstitution = false
            configuration.addsToRecentItems = false
            NSWorkspace.shared.open([file], withApplicationAt: application, configuration: configuration) {
                app, error in
                let accepted = app != nil && error == nil
                Task { @MainActor in completion(accepted) }
            }
        }
    }

    func beginOpenWith(
        support: URL, discover: @escaping OpenWithFiles.Discover,
        stillInstalled: @escaping OpenWithFiles.Installed = OpenWithFiles.checkInstallation,
        reveal: @escaping (URL) -> Bool,
        launch: @escaping OpenWithReview.Launch
    ) {
        guard canOpenWith, let parent = hostWindow, let source = document as? TextDocument else { return }
        OpenWithReview(
            self, source: source, support: support, discover: discover, stillInstalled: stillInstalled, reveal: reveal,
            launch: launch
        ).show(parent)
    }
}

/// Serialize disk and Launch Services work. A cancelled synchronous query can outlive the sheet.
private actor OpenWithWorker {
    static let shared = OpenWithWorker()
    func run<T: Sendable>(_ work: @Sendable () throws -> T) throws -> T {
        try Task.checkCancellation()
        return try work()
    }
}

/// DS-41–45, DS-52, DS-67, DS-70–74, DS-97, DS-107. Only the labeled action opens a file.
@MainActor final class OpenWithReview: NSObject {
    typealias Launch = @MainActor (URL, URL, @escaping @MainActor @Sendable (Bool) -> Void) -> Void

    private let files: OpenWithFiles
    private let discover: OpenWithFiles.Discover
    private let launch: Launch
    private let reveal: (URL) -> Bool
    private let saved: OpenWithFiles.Saved?
    private weak var pane: EditorWindowController?
    private let isCurrent: () -> Bool
    private let form = FormPanel(
        title: Strings.text("openWith.title", "Open With"), identifier: "openWith.sheet",
        size: NSSize(width: 640, height: 430))
    private let version = NSPopUpButton()
    private let application = NSPopUpButton()
    private let details = NSTextField(wrappingLabelWithString: "")
    private let path = NSTextField(labelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private weak var open: NSButton?
    private weak var copies: NSButton?
    private weak var cancel: NSButton?
    private var choices = [OpenWithApplication]()
    private var job: Task<Void, Never>?
    private var usingSaved: Bool { version.selectedItem?.tag == 1 }

    fileprivate static func saved(_ source: TextDocument) -> OpenWithFiles.Saved? {
        guard let url = source.diskURL, let digest = source.originalDiskFingerprint,
            let identity = source.diskReadIdentity, identity.size <= OpenWithFiles.maximumBytes,
            OpenWithFiles.visible(url.path)
        else { return nil }
        return .init(url: url, identity: identity, digest: digest)
    }

    fileprivate init(
        _ pane: EditorWindowController, source: TextDocument, support: URL,
        discover: @escaping OpenWithFiles.Discover, stillInstalled: @escaping OpenWithFiles.Installed,
        reveal: @escaping (URL) -> Bool, launch: @escaping Launch
    ) {
        self.pane = pane
        self.discover = discover
        self.reveal = reveal
        self.launch = launch
        saved = Self.saved(source)
        let original = source.fileURL, disk = source.diskURL, digest = source.originalDiskFingerprint
        let identity = source.diskReadIdentity, edited = source.hasUnsavedState
        let revision = source.editor.revision, epoch = source.loadEpoch, format = source.format
        let name = original?.lastPathComponent ?? "Untitled.txt"
        files = OpenWithFiles(
            support: support, filename: OpenWithFiles.visible(name) && !name.hasPrefix(".") ? name : "Copy.txt",
            stillInstalled: stillInstalled)
        isCurrent = { [weak pane, weak source, weak editor = pane.activeEditor] in
            guard let pane, let source, pane.document === source, pane.activeEditor === editor else { return false }
            return pane.openWithSourceAvailable && source.fileURL == original && source.diskURL == disk
                && source.loadEpoch == epoch && source.editor.revision == revision && source.format == format
                && source.diskReadIdentity == identity && source.originalDiskFingerprint == digest
                && source.hasUnsavedState == edited
        }
        super.init()
        let document = NSTextField(labelWithString: saved?.url.path ?? files.filename)
        document.identifier = .init("openWith.document")
        document.font = .preferredFont(forTextStyle: .headline)
        document.lineBreakMode = .byTruncatingMiddle
        document.toolTip = document.stringValue
        document.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        form.add(document)
        if saved != nil {
            version.addItem(withTitle: Strings.text("openWith.saved", "Saved File"))
            version.lastItem?.tag = 1
        }
        if source.editor.byteLength <= SizePolicy.standard.editorTransform {
            version.addItem(withTitle: Strings.text("openWith.copy", "Private Copy of Current Text"))
            version.lastItem?.tag = 2
        }
        if edited { version.selectItem(withTag: 2) }
    }

    fileprivate func show(_ parent: NSWindow) {
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 540, height: 408)
        form.window.isRestorable = false
        addPopup(
            version, id: "openWith.version", title: Strings.text("openWith.version", "Version"), action: #selector(load)
        )
        details.identifier = .init("openWith.details")
        form.add(details)
        addPopup(
            application, id: "openWith.application", title: Strings.text("openWith.application", "Application"),
            action: #selector(choose))
        path.identifier = .init("openWith.path")
        path.lineBreakMode = .byTruncatingMiddle
        path.isSelectable = true
        path.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        path.setAccessibilityLabel(Strings.text("openWith.path", "Application location"))
        form.add(path)
        form.note(
            Strings.text(
                "openWith.trust",
                "Choose an app you trust. It can read, change or share the file and may keep it in its recent items."))
        status.identifier = .init("openWith.status")
        form.add(status)
        form.add(NSView())
        let copies = form.button(Strings.text("openWith.show", "Show Copies in Finder"), identifier: "openWith.copies")
        {
            [weak self] in self?.showCopies()
        }
        let cancel = form.button(Strings.text("form.cancel", "Cancel"), identifier: "openWith.cancel", cancel: true) {
            [weak self] in self?.form.close()
        }
        let open = form.button(Strings.text("openWith.open", "Open Saved File"), identifier: "openWith.open") {
            [weak self] in self?.commit()
        }
        self.copies = copies
        self.cancel = cancel
        self.open = open
        form.window.initialFirstResponder = version
        form.cycleTab(through: [version, application, path, copies, cancel, open])
        form.onClose = { [weak self, weak parent, weak focus = parent.firstResponder] in
            self?.job?.cancel()
            guard let parent, let pane = self?.pane, pane.isPresented, pane.isActiveTab,
                parent.attachedSheet == nil, let focus = focus as? NSView, focus.window === parent
            else { return }
            parent.makeFirstResponder(focus)
        }
        form.show(parent: parent)
        load()
    }

    private func addPopup(_ popup: NSPopUpButton, id: String, title: String, action: Selector) {
        popup.identifier = .init(id)
        popup.target = self
        popup.action = action
        popup.autoenablesItems = false
        popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        popup.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        let label = NSTextField(labelWithString: title)
        label.widthAnchor.constraint(equalToConstant: 106).isActive = true
        ControlPresentation.label(title, control: popup, caption: label)
        form.add(NSStackView(views: [label, popup]))
    }

    private var attached: Bool {
        guard let parent = pane?.hostWindow else { return false }
        return form.acceptsActions && form.window.sheetParent === parent && parent.attachedSheet === form.window
            && form.window.attachedSheet == nil && NSApp.modalWindow == nil
    }

    private func say(_ text: String) {
        status.stringValue = text
        if !text.isEmpty { Announce.say(text, from: form.window) }
    }

    private func label(_ button: NSButton?, _ title: String) {
        guard let button else { return }
        button.title = title
        ControlPresentation.label(Strings.formAction(title, scope: form.window.title), control: button)
    }

    @objc private func load() {
        guard version.isEnabled, let source = pane?.document as? TextDocument else { return }
        job?.cancel()
        copies?.isEnabled = false
        choices.removeAll()
        application.removeAllItems()
        application.addItem(withTitle: Strings.text("openWith.choose", "Choose an App"))
        application.item(at: 0)?.isEnabled = false
        application.isEnabled = false
        open?.isEnabled = false
        path.stringValue = ""
        path.toolTip = nil
        let url = usingSaved ? saved?.url : nil
        if url != nil {
            details.stringValue =
                source.hasUnsavedState
                ? Strings.text(
                    "openWith.dirty",
                    "Opens the original file without your unsaved edits. Changes in the other app can overwrite the saved file."
                )
                : Strings.text(
                    "openWith.original",
                    "Opens the original file. Changes in the other app can overwrite the saved file.")
            label(open, Strings.text("openWith.open", "Open Saved File"))
        } else {
            details.stringValue = Strings.text(
                "openWith.private",
                "Includes unsaved edits without saving the original. Copies stay in TextTank’s Open With Copies folder after Quit, Stop or a failed request. Remove them in Finder after closing them."
            )
            label(open, Strings.text("openWith.create", "Create and Open Copy"))
        }
        say(Strings.text("openWith.finding", "Looking for compatible apps…"))
        job = Task { [weak self, discover, filename = files.filename] in
            let values = try? await OpenWithWorker.shared.run { discover(url, filename) }
            guard !Task.isCancelled, let self, self.form.acceptsActions, let values else { return }
            self.copies?.isEnabled = true
            self.choices = values
            for app in values {
                let item = NSMenuItem(title: app.url.lastPathComponent, action: nil, keyEquivalent: "")
                item.toolTip = app.url.path
                self.application.menu?.addItem(item)
            }
            self.application.selectItem(at: 0)
            self.application.isEnabled = !values.isEmpty
            self.say(
                values.isEmpty
                    ? Strings.text(
                        "openWith.empty",
                        "No compatible app found. Check that the file and app are available on this Mac.")
                    : Strings.text("openWith.ready", "Choose an app and check its location before opening."))
        }
    }

    private var recipient: OpenWithApplication? {
        let index = application.indexOfSelectedItem - 1
        return choices.indices.contains(index) ? choices[index] : nil
    }

    @objc private func choose() {
        guard application.isEnabled, let recipient else { return }
        path.stringValue = recipient.url.path
        path.toolTip = path.stringValue
        open?.isEnabled = isCurrent()
        if open?.isEnabled == true {
            status.stringValue = ""
            Announce.say(path.stringValue, from: form.window)
        } else {
            say(OpenWithFailure.changed.localizedDescription)
        }
    }

    private func busy(_ message: String) {
        job?.cancel()
        open?.isEnabled = false
        version.isEnabled = false
        application.isEnabled = false
        copies?.isEnabled = false
        label(cancel, Strings.text("openWith.stop", "Stop"))
        form.window.makeFirstResponder(cancel)
        say(message)
    }

    private func resume(_ message: String) {
        label(cancel, Strings.text("form.cancel", "Cancel"))
        version.isEnabled = true
        application.isEnabled = !choices.isEmpty
        copies?.isEnabled = true
        open?.isEnabled = recipient != nil && isCurrent()
        say(message)
    }

    private func showCopies() {
        guard attached, copies?.isEnabled == true else { return }
        busy(Strings.text("openWith.checkingFolder", "Checking the copies folder…"))
        job = Task { [weak self, files] in
            let root = try? await OpenWithWorker.shared.run { try files.copiesDirectory(create: false) }
            guard !Task.isCancelled, let self, self.attached else { return }
            let shown = root.map(self.reveal) == true
            self.resume(
                shown
                    ? ""
                    : Strings.text(
                        "openWith.noCopies", "The copies folder is missing or unavailable. Create a copy first."))
        }
    }

    private func commit() {
        guard attached, open?.isEnabled == true, let app = recipient else { return }
        guard isCurrent(), let source = pane?.document as? TextDocument else {
            resume(OpenWithFailure.changed.localizedDescription)
            return
        }
        let target: OpenWithFiles.Version
        if usingSaved, let saved {
            target = .saved(saved)
        } else if !usingSaved, source.editor.byteLength <= SizePolicy.standard.editorTransform,
            let bytes = source.editor.checkedUTF8Data
        {
            target = .copy(bytes, source.format)
        } else {
            resume(OpenWithFailure.copy.localizedDescription)
            return
        }
        busy(Strings.text("openWith.checking", "Checking the file and app…"))
        job = Task { [weak self, files, discover] in
            do {
                let url = try await OpenWithWorker.shared.run {
                    try files.prepare(target, for: app, discover: discover)
                }
                guard !Task.isCancelled, let self, self.attached else { return }
                guard self.isCurrent(), self.recipient == app else {
                    self.resume(OpenWithFailure.changed.localizedDescription)
                    return
                }
                let copy = !self.usingSaved
                self.launch(url, app.url) { [weak pane = self.pane] accepted in
                    let message: String
                    if accepted {
                        message =
                            copy
                            ? Strings.text(
                                "openWith.copySent",
                                "Requested opening the private copy. Use Open With to show copies in Finder.")
                            : Strings.text("openWith.sent", "Requested opening the saved file in the selected app.")
                    } else {
                        message =
                            copy
                            ? Strings.text(
                                "openWith.copyNotSent",
                                "Couldn’t confirm opening. The copy remains available in Open With.")
                            : Strings.text(
                                "openWith.notSent",
                                "Couldn’t confirm opening. Check the selected app before trying again.")
                    }
                    pane?.showTransientStatus(message)
                }
                self.form.close()
            } catch {
                guard !Task.isCancelled, let self, self.attached else { return }
                let failure = (error as? OpenWithFailure) ?? (self.usingSaved ? .saved : .copy)
                self.resume(failure.localizedDescription)
            }
        }
    }
}
