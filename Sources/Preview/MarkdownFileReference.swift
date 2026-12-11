// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import EditorBridge
import TextTankCore

extension EditorWindowController {
    func canDropFileReference(in editor: TTEditor) -> Bool {
        !host.hasAttachedSheet && NSApp.modalWindow == nil && fileReferenceEditorIsReady(editor)
    }

    var canChooseFileReference: Bool {
        let editor = activeEditor
        return isActiveTab && sourceOwnsCommandFocus && !previewHasFocus && canDropFileReference(in: editor)
            && editor.selectionCount == 1 && !editor.selectionIsRectangular
    }

    @objc func chooseFileReference(_ sender: Any?) {
        guard canChooseFileReference, matchesSourceContext(sender),
            let target = FileReferenceInsertion(
                self, editor: activeEditor, byte: activeEditor.selectionCaret, keyboard: true)
        else { return }
        Task { await target.chooseFile() }
    }

    func reviewDroppedFileReference(_ file: URL, at byte: Int, in editor: TTEditor) {
        guard let target = FileReferenceInsertion(self, editor: editor, byte: byte, keyboard: false) else { return }
        // Let AppKit finish its drag before presenting a sheet on the workspace window.
        RunLoop.main.perform(inModes: [.default]) {
            Task { @MainActor in
                let base = await target.captureBase()
                await target.review(file, base: base)
            }
        }
    }

    fileprivate func fileReferenceEditorIsReady(_ editor: TTEditor) -> Bool {
        guard let doc = document as? TextDocument, let window = hostWindow else { return false }
        return isPresented && viewMode != .preview && previewKind == .markdown
            && views.contains(where: { $0 === editor }) && editor.window === window
            && !editor.isHiddenOrHasHiddenAncestor
            && !editor.readOnly && host.acceptsDocumentCreation && !host.tabCommands.isBusy
            && !host.tabCommands.isReopening
            && !host.tabCommands.isTerminating && !TextDocument.quitIsCertain
            && EditorServices.current?.reviewingTermination() != true && !CompareCommandScope.blocksWorkspace
            && doc.isOpen && !doc.isHeldForQuit && !doc.hasPendingRelocation
            && (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true
    }
}

/// A drop does not consume the selection. Bind its byte offset to the mounted Scintilla view.
@MainActor private final class FileReferenceInsertion {
    private weak var owner: EditorWindowController?
    private weak var document: TextDocument?
    private weak var editor: TTEditor?
    private let revision: UInt
    private let epoch: UInt
    private let slot: GroupSlot
    private let mode: DocumentViewMode
    private let format: FileFormat
    private let keyboardAnchor: Int?
    private let byte: Int
    private let source: URL?
    private let sourceDisk: URL?
    private let sourceIdentity: FileSignature?

    init?(_ owner: EditorWindowController, editor: TTEditor, byte: Int, keyboard: Bool) {
        guard owner.canDropFileReference(in: editor), let document = owner.document as? TextDocument,
            let tab = owner.tabID, let group = owner.host.model.groups.first(where: { $0.activeTab == tab }),
            (0...editor.byteLength).contains(byte)
        else { return nil }
        self.owner = owner
        self.document = document
        self.editor = editor
        self.byte = byte
        revision = editor.revision
        epoch = document.loadEpoch
        slot = group.slot
        mode = owner.viewMode
        format = document.format
        keyboardAnchor = keyboard ? editor.selectionAnchor : nil
        source = document.fileURL
        sourceDisk = document.diskURL
        sourceIdentity = document.diskReadIdentity
    }

    private var isCurrent: Bool {
        guard let owner, let document, let editor, let tab = owner.tabID else { return false }
        return owner.fileReferenceEditorIsReady(editor) && owner.document === document
            && owner.host.model.groups.first(where: { $0.activeTab == tab })?.slot == slot
            && owner.viewMode == mode && document.loadEpoch == epoch && document.format == format
            && document.fileURL?.absoluteString == source?.absoluteString
            && document.diskURL?.absoluteString == sourceDisk?.absoluteString
            && editor.revision == revision
            && (keyboardAnchor.map {
                owner.isActiveTab && owner.activeEditor === editor && editor.selectionAnchor == $0
                    && editor.selectionCaret == byte && editor.selectionCount == 1 && !editor.selectionIsRectangular
            }
                ?? true)
    }

    private var windowForPresentation: NSWindow? {
        guard isCurrent, let owner, !owner.host.hasAttachedSheet, NSApp.modalWindow == nil else { return nil }
        return owner.hostWindow
    }

    func captureBase() async -> FileReferenceBase? {
        guard let source, let sourceIdentity else { return nil }
        return try? await FileReferenceProbe.read(source) {
            try FileReferenceBase.capture($0, matching: sourceIdentity)
        }
    }

    func chooseFile() async {
        let base = await captureBase()
        guard let window = windowForPresentation else { return }
        let picker = NSOpenPanel()
        picker.title = Strings.text("reference.insert.title", "Insert File Reference")
        picker.prompt = Strings.text("reference.insert.choose", "Choose File")
        picker.message = Strings.text("reference.insert.choose.message", "Choose a local file to reference.")
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.canDownloadUbiquitousContents = false
        picker.resolvesAliases = false
        picker.beginSheetModal(for: window) { [self] response in
            guard response == .OK, picker.urls.count == 1, let file = picker.url else { return }
            RunLoop.main.perform(inModes: [.default]) {
                Task { @MainActor in await self.review(file, base: base) }
            }
        }
    }

    func review(_ file: URL, base: FileReferenceBase?) async {
        guard windowForPresentation != nil else { return }
        do {
            let identity = try await FileReferenceProbe.read(file) { try FileReferenceProbe.fileIdentity($0) }
            guard let window = windowForPresentation else { throw FormFailure.documentChanged }
            FileReferenceReview(target: self, file: file, identity: identity, base: base).show(in: window)
        } catch {
            owner?.showTransientStatus(error.localizedDescription)
        }
    }

    func requireCurrent() throws {
        guard isCurrent else { throw FormFailure.documentChanged }
    }

    func insert(_ text: String) throws {
        try requireCurrent()
        guard let editor else { throw FormFailure.documentChanged }
        _ = try FileCodec.encode(text, format: format)
        let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
            in: editor,
            reason: Strings.text("reference.insert.macro", "File reference insertion is not recorded in macros."))
        let undo = editor.exchangeNextUndoName(Strings.text("reference.insert.title", "Insert File Reference"))
        defer { _ = editor.exchangeNextUndoName(undo) }
        let applied = editor.replaceRanges(
            [TTByteRange(location: byte, length: 0)], withTexts: [text], expectedRevision: revision)
        finish?(applied)
        guard applied else { throw FormFailure.documentChanged }
    }

    func focusEditor() {
        guard let owner, let editor, owner.isPresented, editor.window === owner.hostWindow else { return }
        _ = owner.hostWindow?.makeFirstResponder(editor)
    }

    func open(_ file: URL, identity: WorkspaceLocationIdentity) async {
        do {
            let current = try await FileReferenceProbe.read(file) { try FileReferenceProbe.fileIdentity($0) }
            guard current == identity else {
                throw FormFailure.documentChanged
            }
            try requireCurrent()
        } catch {
            owner?.showTransientStatus(error.localizedDescription)
            return
        }
        let accessed = file.startAccessingSecurityScopedResource()
        NSDocumentController.shared.openDocument(withContentsOf: file, display: true) { _, _, error in
            if accessed { file.stopAccessingSecurityScopedResource() }
            if let error,
                (error as NSError).domain != NSCocoaErrorDomain || (error as NSError).code != NSUserCancelledError
            {
                NSApp.presentError(error)
            }
        }
    }
}

private struct FileReferenceBase: Equatable, Sendable {
    let source: URL
    let file: WorkspaceLocationIdentity
    let folder: WorkspaceLocationIdentity

    static func capture(_ source: URL, matching expected: FileSignature) throws -> Self {
        let identity = try WorkspaceLocationIdentity.inspect(source, directory: false)
        guard identity.device == expected.device, identity.inode == expected.inode else {
            throw FormFailure.documentChanged
        }
        return try Self(
            source: source, file: identity,
            folder: WorkspaceLocationIdentity.inspect(source.deletingLastPathComponent(), directory: true))
    }

    func verify() throws {
        guard try WorkspaceLocationIdentity.inspect(source, directory: false) == file,
            try WorkspaceLocationIdentity.inspect(source.deletingLastPathComponent(), directory: true) == folder
        else { throw FormFailure.documentChanged }
    }
}

private enum FileReferenceProbe {
    static func read<Value: Sendable>(_ url: URL, read: @escaping @Sendable (URL) throws -> Value) async throws -> Value
    {
        let work = Task.detached(priority: .userInitiated) {
            FileProbePool.shared.value(for: url, within: 0.2) { file in
                Result {
                    let accessed = file.startAccessingSecurityScopedResource()
                    defer { if accessed { file.stopAccessingSecurityScopedResource() } }
                    return try read(file)
                }
            }
        }
        guard let result = await work.value else {
            throw WorkspaceError.invalid(
                Strings.text(
                    "reference.insert.unavailable",
                    "The location isn’t responding. Check the file in Finder and try again."))
        }
        try Task.checkCancellation()
        return try result.get()
    }

    static func fileIdentity(_ url: URL) throws -> WorkspaceLocationIdentity {
        try WorkspaceStore.validateLocalURL(url)
        guard url.path.utf8.count <= 4096, !url.path.unicodeScalars.contains(where: isPathControl) else {
            throw WorkspaceError.invalid(
                Strings.text(
                    "reference.insert.invalidPath", "Choose a file with a shorter path and without control characters.")
            )
        }
        return try FileResidency.withoutDownloads {
            // Open only the directory. A local placeholder or unreadable file can
            // still have a stable path identity without materializing its contents.
            let directory = FileResidency.noFollowPath(url.deletingLastPathComponent().path)
            let descriptor = Darwin.open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(descriptor) }
            var metadata = stat(), volume = statfs()
            guard fstatfs(descriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
                fstatat(descriptor, url.lastPathComponent, &metadata, AT_SYMLINK_NOFOLLOW) == 0,
                metadata.st_mode & S_IFMT == S_IFREG
            else { throw WorkspaceError.unsafeLocation }
            return WorkspaceLocationIdentity(
                device: Int64(metadata.st_dev), inode: UInt64(metadata.st_ino),
                createdSeconds: metadata.st_birthtimespec.tv_sec, createdNanoseconds: metadata.st_birthtimespec.tv_nsec)
        }
    }

    private static func isPathControl(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: return true
        default: break
        }
        // Direction overrides could conceal the full user-visible path. Ordinary
        // right-to-left text and joiners in names remain supported.
        return (0x202a...0x202e).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }
}

@MainActor private final class FileReferenceReview {
    private enum Action: String, CaseIterable {
        case open, path, link
        var id: String { "fileReference." + rawValue }
    }

    private let target: FileReferenceInsertion
    private let file: URL
    private let identity: WorkspaceLocationIdentity
    private let base: FileReferenceBase?
    private let markup: String?
    private let form = FormPanel(
        title: Strings.text("reference.insert.title", "Insert File Reference"),
        identifier: "fileReference", size: NSSize(width: 620, height: 340))
    private var work: Task<Void, Never>?

    init(target: FileReferenceInsertion, file: URL, identity: WorkspaceLocationIdentity, base: FileReferenceBase?) {
        self.target = target
        self.file = file
        self.identity = identity
        self.base = base
        markup = base.flatMap { base in
            let destination = MarkdownHeadingLink.destination(file: file, source: base.source, fragment: nil)
            guard !destination.isEmpty, destination.utf8.count < 2048 else { return nil }
            return MarkdownHeadingLink.markup(
                file: file, source: base.source, fragment: nil, label: file.lastPathComponent)
        }
    }

    func show(in window: NSWindow) {
        form.retainPresentationOwner(self)
        form.window.isRestorable = false
        let pathTitle = Strings.text("reference.insert.preview.path", "Absolute path")
        let linkTitle = Strings.text("reference.insert.preview.link", "Relative Markdown link")
        let linkUnavailable =
            base == nil
            ? Strings.text(
                "reference.insert.save", "Save this document in a verified local folder to insert a relative link.")
            : Strings.text("reference.insert.longLink", "The relative path is too long for a Markdown link.")
        let scroll = NSTextView.scrollableTextView()
        let review = scroll.documentView as! NSTextView
        review.identifier = .init("fileReference.disclosure")
        review.isEditable = false
        review.isRichText = false
        review.isSelectable = true
        review.isAutomaticLinkDetectionEnabled = false
        review.textContainerInset = NSSize(width: 6, height: 6)
        review.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        review.setAccessibilityLabel(Strings.text("reference.insert.preview.accessibility", "File reference text"))
        review.string = pathTitle + "\n" + file.path + "\n\n" + linkTitle + "\n" + (markup ?? linkUnavailable)
        scroll.borderType = .bezelBorder
        form.note(
            Strings.text(
                "reference.insert.preview.note",
                "Choose how to use this file. Insert Path adds its absolute location to your document."))
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        let cancel = form.button(
            Strings.text("reference.insert.cancel", "Cancel"), identifier: "fileReference.cancel", cancel: true
        ) { [weak form] in form?.close() }
        let open = form.button(Strings.text("reference.insert.open", "Open File"), identifier: Action.open.id) {
            [weak self] in self?.perform(.open)
        }
        let path = form.button(Strings.text("reference.insert.path", "Insert Path"), identifier: Action.path.id) {
            [weak self] in self?.perform(.path)
        }
        let link = form.button(
            Strings.text("reference.insert.link", "Insert Relative Link"), identifier: Action.link.id
        ) {
            [weak self] in self?.perform(.link)
        }
        link.isEnabled = markup != nil
        form.onClose = { [weak self] in self?.work?.cancel() }
        form.cycleTab(through: [review, cancel, open, path, link])
        form.window.initialFirstResponder = cancel
        form.show(parent: window)
    }

    private func perform(_ action: Action) {
        guard work == nil, form.acceptsActions, action != .link || markup != nil else { return }
        updateButtons(busy: true)
        form.clearValidation()
        work = Task {
            defer {
                work = nil
                if form.acceptsActions { updateButtons(busy: false) }
            }
            do {
                try target.requireCurrent()
                let requiredBase = action == .link ? base : nil
                let current = try await FileReferenceProbe.read(file) { url in
                    let current = try FileReferenceProbe.fileIdentity(url)
                    try requiredBase?.verify()
                    return current
                }
                guard current == identity else {
                    throw WorkspaceError.invalid(
                        Strings.text("reference.insert.changed", "The file changed. Cancel and choose it again."))
                }
                guard !Task.isCancelled, form.acceptsActions else { return }
                try target.requireCurrent()
                if action == .open {
                    form.close()
                    // The sheet close invalidates its own worker. Starting from
                    // this explicit choice, verify again after that UI boundary.
                    Task { await target.open(file, identity: identity) }
                } else {
                    guard let text = action == .path ? file.path : markup else { return }
                    try target.insert(text)
                    form.close()
                    target.focusEditor()
                }
            } catch {
                if !Task.isCancelled, form.acceptsActions { form.showValidation(error) }
            }
        }
    }

    private func updateButtons(busy: Bool) {
        for action in Action.allCases {
            form.setActionEnabled(action.id, !busy && (action != .link || markup != nil))
        }
    }
}
