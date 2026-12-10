// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import EditorBridge
import TextTankCore

extension EditorWindowController {
    var canInsertDocumentLink: Bool {
        let editor = activeEditor
        return isActiveTab && sourceOwnsCommandFocus && !previewHasFocus && viewMode != .preview
            && previewKind == .markdown && !editor.readOnly && editor.selectionCount == 1
            && !editor.selectionIsRectangular && !host.isMutatingGroups
            && (hostWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true
    }

    @objc func insertDocumentLink(_ sender: Any?) {
        guard canInsertDocumentLink, let window = hostWindow, let doc = document as? TextDocument,
            doc.isOpen, !doc.isHeldForQuit, !doc.hasPendingRelocation,
            let browser = EditorServices.current?.workspaceBrowser
        else { return }
        guard let source = doc.fileURL else {
            showTransientStatus(
                Strings.text(
                    "link.insert.save", "Save this Markdown document to give relative links a starting folder."))
            return
        }
        let editor = activeEditor
        guard editor.selectionEnd - editor.selectionStart <= 4096 else {
            showTransientStatus(
                Strings.text(
                    "link.insert.selection", "Use a caret or select a single line of up to 4 KB for the link label."))
            return
        }
        let selected = editor.selectedText
        guard selected.utf8.count == editor.selectionEnd - editor.selectionStart,
            selected.rangeOfCharacter(from: .controlCharacters) == nil
        else {
            showTransientStatus(
                Strings.text(
                    "link.insert.selection", "Use a caret or select a single line of up to 4 KB for the link label."))
            return
        }

        let epoch = doc.loadEpoch, revision = editor.revision
        let anchor = editor.selectionAnchor, caret = editor.selectionCaret
        let current = { [weak self, weak doc, weak editor] in
            guard let self, let doc, let editor else { return false }
            return isActiveTab && isPresented && !host.isMutatingGroups && document === doc
                && activeEditor === editor && !editor.readOnly && viewMode != .preview && previewKind == .markdown
                && doc.isOpen && !doc.isHeldForQuit && !doc.hasPendingRelocation && doc.loadEpoch == epoch
                && editor.revision == revision
                && doc.fileURL == source && editor.selectionCount == 1 && !editor.selectionIsRectangular
                && editor.selectionAnchor == anchor && editor.selectionCaret == caret
        }
        let chooser = MarkdownDocumentLinkChooser(source: source, selectedLabel: selected, browser: browser) { markup in
            guard current() else { throw FormFailure.documentChanged }
            _ = try FileCodec.encode(markup, format: doc.format)
            let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
                in: editor,
                reason: Strings.text("link.insert.macro", "Document link insertion is not recorded in macros."))
            let previous = editor.exchangeNextUndoName(Strings.text("link.insert.undo", "Insert Document Link"))
            defer { _ = editor.exchangeNextUndoName(previous) }
            let range = TTByteRange(location: min(anchor, caret), length: abs(anchor - caret))
            let didInsert = editor.replaceRanges([range], withTexts: [markup], expectedRevision: revision)
            finish?(didInsert)
            guard didInsert else { throw FormFailure.documentChanged }
        }
        chooser.show(in: window)
    }
}

/// A single sheet searches file names first, then reads headings only for the chosen local file.
@MainActor final class MarkdownDocumentLinkChooser {
    let panel = ChoicePanel(
        title: Strings.text("link.insert.title", "Insert Document Link"), identifier: "markdown.insertLink",
        action: Strings.text("link.insert.next", "Choose File"),
        filterLabel: Strings.text("link.insert.files", "Search workspace files"))
    private let status = NSTextField(wrappingLabelWithString: "")
    private let source: URL
    private let selectedLabel: String
    private let browser: WorkspaceBrowserController
    private let insert: (String) throws -> Void
    private var inventory: WorkspaceFileIndex?
    private var visibleFiles: [WorkspaceFileIndex.File] = []
    private var file: WorkspaceFileIndex.File?
    private var headings: [MarkdownHeading] = []
    private var identity: FileSignature?
    private var openVersion: OpenVersion?
    private var busy = false
    private var work: Task<Void, Never>?
    private var progress = Progress(totalUnitCount: 1)
    private weak var back: NSButton?

    private struct OpenVersion: Equatable {
        let id: DocumentID
        let revision: UInt
        let epoch: UInt
        @MainActor init(_ doc: TextDocument) {
            id = doc.runtimeID
            revision = doc.editor.revision
            epoch = doc.loadEpoch
        }
    }

    init(
        source: URL, selectedLabel: String, browser: WorkspaceBrowserController,
        insert: @escaping (String) throws -> Void
    ) {
        self.source = source
        self.selectedLabel = selectedLabel
        self.browser = browser
        self.insert = insert
    }

    func show(in window: NSWindow) {
        panel.retainController(self)
        status.identifier = .init("markdown.insertLink.status")
        panel.form.add(status)
        back = panel.form.button(
            Strings.text("link.insert.back", "Choose Another File"), identifier: "markdown.insertLink.back"
        ) { [weak self] in
            self?.showFiles()
        }
        panel.filteredRows = { [weak self] query in self?.rows(query) ?? [] }
        panel.canChoose = { [weak self] in self?.busy == false }
        panel.choose = { [weak self] id in
            try self?.choose(id)
            return false
        }
        panel.onClose = { [weak self] in self?.cancelWork() }
        panel.cycleKeyboardFocus(including: back.map { [$0] } ?? [])
        let cycleTab = panel.form.window.localKeyDown
        panel.form.window.localKeyDown = { [weak panel] event in
            if cycleTab?(event) == true { return true }
            guard let panel, event.keyCode == 125,
                event.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty,
                let field = panel.filter.currentEditor(), panel.form.window.firstResponder === field,
                (field as? NSTextView)?.hasMarkedText() == false, panel.selectedID != nil
            else { return false }
            return panel.form.window.makeFirstResponder(panel.table)
        }
        showFiles()
        panel.show(parent: window)
        let roots = browser.store.state.folders
        guard !roots.isEmpty else { return }
        let worker = Task.detached(priority: .utility) { WorkspaceFileIndex.scan(roots) }
        work = Task { [weak self] in
            let index = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            inventory = index
            panel.refresh()
            Announce.say(status.stringValue, from: status)
        }
    }

    private func cancelWork() {
        progress.cancel()
        work?.cancel()
        work = nil
    }

    private func showFiles() {
        cancelWork()
        file = nil
        identity = nil
        openVersion = nil
        headings = []
        busy = false
        back?.isHidden = true
        panel.setActionTitle(Strings.text("link.insert.next", "Choose File"))
        setFilter(Strings.text("link.insert.files", "Search workspace files"))
        status.stringValue =
            browser.store.state.folders.isEmpty
            ? Strings.text("link.insert.noRoots", "Add a workspace folder to search its files.")
            : Strings.text("link.insert.searching", "Reading workspace file names…")
        panel.emptyMessage = Strings.text("link.insert.noFiles", "No matching files")
        panel.refresh()
    }

    private func setFilter(_ label: String) {
        panel.filter.stringValue = ""
        panel.filter.placeholderString = label
        ControlPresentation.label(label, control: panel.filter)
        panel.form.clearValidation()
        if panel.form.window.isVisible { panel.form.window.makeFirstResponder(panel.filter) }
    }

    private func rows(_ query: String) -> [ChoicePanel.Row] {
        guard let file else {
            guard let inventory else { return [] }
            let matches = inventory.matches(query, limit: 201)
            visibleFiles = Array(matches.prefix(200))
            status.stringValue =
                matches.count > 200
                ? Strings.text("link.insert.moreFiles", "Showing the first 200 matches. Refine the search.")
                : Strings.text("link.insert.chooseFile", "Choose a file to see its link and any available headings.")
            if inventory.limited || inventory.unreadable > 0 || inventory.onlineOnly > 0 {
                status.stringValue +=
                    " "
                    + Strings.text(
                        "link.insert.partial",
                        "Partial results. Some files or folders were unavailable or the scan reached its limit.")
            }
            return visibleFiles.map {
                .init(
                    id: $0.url.absoluteString, title: $0.url.lastPathComponent,
                    detail: MarkdownHeadingLink.destination(file: $0.url, source: source, fragment: nil))
            }
        }
        guard identity != nil else { return [] }
        let fileName = file.url.lastPathComponent
        let fileRow = ChoicePanel.Row(id: "file", title: fileName, detail: destination(nil))
        var result = query.isEmpty || fileName.localizedCaseInsensitiveContains(query) ? [fileRow] : []
        for (index, heading) in headings.enumerated()
        where query.isEmpty || heading.title.localizedCaseInsensitiveContains(query) {
            result.append(.init(id: String(index), title: heading.title, detail: destination(heading.fragment)))
            if result.count == 200 { break }
        }
        return result
    }

    private func destination(_ fragment: String?) -> String {
        guard let file else { return "" }
        return MarkdownHeadingLink.destination(file: file.url, source: source, fragment: fragment)
    }

    private func choose(_ id: String) throws {
        guard !busy else { return }
        guard let file else {
            guard let match = visibleFiles.first(where: { $0.url.absoluteString == id }),
                browser.store.contains(match.root)
            else { throw FormFailure.documentChanged }
            load(match)
            return
        }
        guard let identity, browser.store.contains(file.root) else { throw FormFailure.documentChanged }
        let heading: MarkdownHeading?
        if id == "file" {
            heading = nil
        } else {
            guard let index = Int(id), headings.indices.contains(index) else { throw FormFailure.documentChanged }
            heading = headings[index]
        }
        let label = selectedLabel.isEmpty ? (heading?.title ?? file.url.lastPathComponent) : selectedLabel
        let safeLabel = label.components(separatedBy: .controlCharacters).joined(separator: " ")
        let markup = MarkdownHeadingLink.markup(
            file: file.url, source: source, fragment: heading?.fragment, label: safeLabel)
        busy = true
        panel.refresh()
        let worker = Task.detached(priority: .userInitiated) { try FileInformationMetadata.read(file.url).identity }
        work = Task { [weak self] in
            let checked = await worker.result
            guard let self, !Task.isCancelled else { return }
            busy = false
            do {
                guard try checked.get() == identity, browser.store.contains(file.root) else {
                    throw FormFailure.documentChanged
                }
                if heading != nil,
                    try Self.openDocument(file.url, identity: identity).map(OpenVersion.init) != openVersion
                {
                    throw FormFailure.documentChanged
                }
                try insert(markup)
                panel.form.close()
            } catch {
                panel.form.showValidation(error, field: panel.filter)
                panel.refresh()
            }
        }
    }

    private static func openDocument(_ url: URL, identity: FileSignature) throws -> TextDocument? {
        let path = url.standardizedFileURL
        let matches = try NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }.filter { doc in
            guard doc.isOpen else { return false }
            let samePath = doc.fileURL?.standardizedFileURL == path || doc.diskURL?.standardizedFileURL == path
            let sameItem =
                doc.diskReadIdentity.map { $0.device == identity.device && $0.inode == identity.inode } == true
            if samePath && !sameItem { throw FormFailure.documentChanged }
            return sameItem
        }
        guard matches.count <= 1 else {
            throw WorkspaceError.invalid(
                Strings.text(
                    "link.insert.ambiguous",
                    "Several open documents refer to this file. Close the other version to choose a heading."))
        }
        return matches.first
    }

    private nonisolated static func readHeadings(
        _ file: WorkspaceFileIndex.File, buffer: Data?, progress: Progress,
        cancellation: FolderSearchCancellation
    ) throws -> [MarkdownHeading] {
        let limit = SizePolicy.standard.functionNavigation
        let bytes: Data
        if let buffer {
            bytes = buffer
        } else {
            let root = try FolderSearch.openCanonicalDirectory(file.root)
            defer { close(root.fd) }
            let data = try FolderSearch.readFile(
                file.url, root: file.root, rootFD: root.fd, maximumBytes: limit,
                inspectionRemaining: limit, deadline: ProcessInfo.processInfo.systemUptime + 5,
                cancellation: cancellation
            ) { _ in }
            let text = try FileCodec.decode(data).text
            guard text.utf8.count <= limit else { throw PrivateFileError.tooLarge(limit: limit, url: file.url) }
            bytes = Data(text.utf8)
        }
        try Task.checkCancellation()
        let tree = TTStructureSnapshot.parse(
            grammar: "markdown", bytes: bytes, previous: nil, prefix: 0, suffix: 0, progress: progress)
        guard let headings = MarkdownHeading.index(tree, bytes: bytes, progress: progress, requireComplete: true) else {
            throw WorkspaceError.invalid(
                Strings.text(
                    "link.insert.indexLimit", "The heading index could not include every heading within its limits."))
        }
        return headings
    }

    private func load(_ chosen: WorkspaceFileIndex.File) {
        cancelWork()
        progress = Progress(totalUnitCount: 1)
        let progress = progress
        let limit = SizePolicy.standard.functionNavigation
        file = chosen
        identity = nil
        headings = []
        busy = true
        back?.isHidden = false
        panel.setActionTitle(Strings.text("link.insert.apply", "Insert"))
        setFilter(Strings.text("link.insert.headings", "Search this file’s headings"))
        panel.emptyMessage = nil
        status.stringValue = Strings.text("link.insert.loading", "Checking the chosen file…")
        panel.refresh()

        let markdown = PreviewKind.kind(languageID: "", fileExtension: chosen.url.pathExtension) == .markdown
        let metadata = Task.detached(priority: .userInitiated) { try FileInformationMetadata.read(chosen.url).identity }
        work = Task { [weak self] in
            let resolved = await metadata.result
            guard let self, !Task.isCancelled else { return }
            do {
                let info = try resolved.get()
                identity = info
                openVersion = nil
                status.stringValue = Strings.text(
                    "link.insert.review", "Choose the file or a heading. Each row shows the relative destination.")
                if markdown {
                    do {
                        let doc = try Self.openDocument(chosen.url, identity: info)
                        let version = doc.map(OpenVersion.init)
                        let buffer: Data?
                        if let doc {
                            guard doc.editor.byteLength <= limit, let capture = doc.editor.checkedUTF8Data else {
                                throw PrivateFileError.tooLarge(limit: limit, url: chosen.url)
                            }
                            buffer = capture
                        } else {
                            guard info.size <= limit else {
                                throw PrivateFileError.tooLarge(limit: limit, url: chosen.url)
                            }
                            buffer = nil
                        }
                        let cancellation = FolderSearchCancellation()
                        let reader = Task.detached(priority: .userInitiated) {
                            try Self.readHeadings(
                                chosen, buffer: buffer, progress: progress, cancellation: cancellation)
                        }
                        let found = await withTaskCancellationHandler {
                            await reader.result
                        } onCancel: {
                            cancellation.cancel()
                            reader.cancel()
                        }
                        guard !Task.isCancelled else { return }
                        headings = try found.get()
                        openVersion = version
                    } catch {
                        status.stringValue =
                            Strings.text("link.insert.onlyFile", "Only the file link is available.") + " "
                            + error.localizedDescription
                    }
                }
                if headings.count >= 200 {
                    status.stringValue +=
                        " "
                        + Strings.text(
                            "link.insert.moreHeadings", "Filter to find headings beyond the first 200 results.")
                }
                panel.emptyMessage = Strings.text("link.insert.noHeading", "No matching target")
            } catch { status.stringValue = error.localizedDescription }
            busy = false
            panel.refresh()
            Announce.say(status.stringValue, from: status)
        }
    }
}
