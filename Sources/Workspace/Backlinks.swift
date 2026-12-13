// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension EditorWindowController {
    var canRepairMarkdownLinks: Bool {
        guard canRelocateDocument, !host.hasAttachedSheet, let doc = document as? TextDocument,
            !doc.isHeldForQuit, let repair = LinkRepair(doc),
            let browser = EditorServices.current?.workspaceBrowser
        else { return false }
        return !LinkReview.folders(containing: repair.file, in: browser).isEmpty
    }

    @objc func repairMarkdownLinks(_ sender: Any?) {
        guard canRepairMarkdownLinks, let parent = hostWindow, let review = LinkReview(self, heading: nil) else {
            return
        }
        review.show(in: parent)
    }

    var canFindBacklinks: Bool {
        guard !host.hasAttachedSheet, !host.isMutatingGroups, !host.tabCommands.isBusy,
            !CompareCommandScope.blocksWorkspace, viewMode != .preview, !previewHasFocus,
            let doc = document as? TextDocument, doc.isOpen, !doc.hasPendingRelocation,
            !doc.isHeldForQuit, let url = doc.diskURL,
            activeEditor.byteLength <= SizePolicy.standard.functionNavigation,
            currentMarkdownHeading != nil, let browser = EditorServices.current?.workspaceBrowser
        else { return false }
        return !LinkReview.folders(containing: url, in: browser).isEmpty
    }

    @objc func findBacklinks(_ sender: Any?) {
        guard canFindBacklinks, let heading = currentMarkdownHeading, let parent = hostWindow,
            let review = LinkReview(self, heading: heading)
        else { return }
        review.show(in: parent)
    }
}

/// DS-20–24, DS-42, DS-67, DS-70–74, DS-90, DS-97, DS-100 and DS-107.
/// Browsing a result never changes the active document. Recheck the origin at the
/// end of the scan and again when the selected match is ready for navigation.
@MainActor final class LinkReview: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private let form: FormPanel
    private let scope = NSPopUpButton()
    private let list = ActivatingTableView()
    private let detail = NSTextView()
    private let status = AnnouncingLabel(wrappingLabelWithString: "")
    private let folders: [URL]
    private let document: TextDocument
    private let pane: EditorWindowController
    private let editor: TTEditor
    private let epoch: UInt
    private let revision: UInt
    private let file: URL
    private let heading: MarkdownHeading?
    private let repair: LinkRepair?
    private var plans = [RepairPlan]()
    private var included = IndexSet()
    private var applying = false
    private var report: String?
    private var includeButton: NSButton?
    private var closeButton: NSButton?
    private var counts = ""
    private static let fileLimit = 16
    private var inspected: MovedLinks.Target?
    private var hits = [ReferenceSearch.Hit]()
    private var work: Task<Void, Never>?
    private var progress: Progress?
    private var selected: ReferenceSearch.Hit? {
        hits.indices.contains(list.selectedRow) ? hits[list.selectedRow] : nil
    }

    static func folders(containing file: URL, in browser: WorkspaceBrowserController) -> [URL] {
        let path = FileResidency.noFollowPath(file.path)
        return browser.store.state.folders.filter { folder in
            let base = FileResidency.noFollowPath(folder.path)
            return base != "/" && path.utf8.starts(with: (base + "/").utf8)
        }.sorted { $0.path.utf8.count > $1.path.utf8.count }
    }

    init?(_ pane: EditorWindowController, heading: MarkdownHeading?) {
        guard let document = pane.document as? TextDocument, let url = document.diskURL,
            let browser = EditorServices.current?.workspaceBrowser
        else { return nil }
        folders = Self.folders(containing: url, in: browser)
        guard !folders.isEmpty else { return nil }
        self.document = document
        self.pane = pane
        self.editor = pane.activeEditor
        self.heading = heading
        repair = heading == nil ? LinkRepair(document) : nil
        guard heading != nil || repair != nil else { return nil }
        epoch = document.loadEpoch
        revision = editor.revision
        file = url
        form = FormPanel(
            title: repair == nil
                ? Strings.text("links.title", "Find Backlinks") : Strings.text("repair.title", "Repair Markdown Links"),
            identifier: "links.review",
            size: NSSize(width: 660, height: 500))
        super.init()
    }

    private func configured(_ root: URL) -> Bool {
        guard form.acceptsActions, let browser = EditorServices.current?.workspaceBrowser else { return false }
        return Self.folders(containing: file, in: browser).contains { $0.path.utf8.elementsEqual(root.path.utf8) }
    }

    private func current(_ root: URL, probe: Bool = true) -> Bool {
        guard form.window.sheetParent == nil || form.window.sheetParent === pane.hostWindow,
            document.isOpen, !document.isHeldForQuit, !document.hasPendingRelocation,
            document.loadEpoch == epoch, document.diskURL?.path.utf8.elementsEqual(file.path.utf8) == true,
            pane.document === document, pane.isActiveTab, pane.activeEditor === editor, editor.revision == revision
        else { return false }
        guard let heading else { return configured(root) && repair?.valid() == true }
        if let inspected, (probe && !inspected.isCurrent()) || (try? inspected.existing()) !== document { return false }
        guard pane.previewKind == .markdown, pane.viewMode != .preview,
            let actual = document.markdownHeadings.last(where: { $0.byte <= editor.selectionCaret }),
            actual.byte == heading.byte, actual.fragment.utf8.elementsEqual(heading.fragment.utf8)
        else { return false }
        guard let browser = EditorServices.current?.workspaceBrowser else { return false }
        return Self.folders(containing: file, in: browser).contains { $0.path.utf8.elementsEqual(root.path.utf8) }
    }

    func show(in parent: NSWindow) {
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: repair == nil ? 510 : 550, height: repair == nil ? 430 : 480)
        let title = NSTextField(labelWithString: "")
        if let heading {
            title.stringValue = String(
                format: Strings.text("links.section", "References to “%@” · #%@"), heading.title, heading.fragment)
        } else if let repair {
            title.stringValue = WorkspaceReferencePresentation.singleLine(
                repair.old.lastPathComponent + " → " + file.lastPathComponent)
        }
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.lineBreakMode = .byTruncatingTail
        title.toolTip = title.stringValue
        form.add(title)
        if repair != nil {
            form.note(
                Strings.text(
                    "repair.note",
                    "Include up to 16 files. Apply opens them and leaves edits unsaved. Undo separately in each tab."))
        }
        scope.identifier = .init("links.folder")
        scope.setAccessibilityLabel(Strings.text("links.folder", "Workspace folder to search"))
        scope.addItems(
            withTitles: folders.map {
                WorkspaceReferencePresentation.singleLine($0.lastPathComponent + " · " + $0.path)
            })
        scope.target = self
        scope.action = #selector(reset)
        scope.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scope.cell?.lineBreakMode = .byTruncatingMiddle
        form.add(scope)
        status.identifier = .init("links.status")
        status.setAccessibilityLabel(Strings.text("links.status", "Link search results"))
        form.add(status)

        let column = NSTableColumn(identifier: .init("reference"))
        column.resizingMask = .autoresizingMask
        list.addTableColumn(column)
        list.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        list.headerView = nil
        list.rowHeight = 28
        list.identifier = .init("links.list")
        list.setAccessibilityLabel(
            repair == nil
                ? Strings.text("links.list", "References by file and line")
                : Strings.text("repair.list", "Files with proposed edits"))
        list.dataSource = self
        list.delegate = self
        list.onActivate = { [weak self] _ in self?.activateRow() }
        list.target = self
        list.doubleAction = #selector(activateRow)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = list
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 85).isActive = true

        let preview = NSScrollView()
        preview.hasVerticalScroller = true
        preview.borderType = .bezelBorder
        detail.identifier = .init("links.detail")
        detail.setAccessibilityLabel(
            repair == nil
                ? Strings.text("links.detail", "Reference and surrounding text")
                : Strings.text("repair.detail", "Path changes and file results"))
        detail.isEditable = false
        detail.isSelectable = true
        detail.isRichText = false
        detail.writingToolsBehavior = .none
        detail.isAutomaticLinkDetectionEnabled = false
        detail.font = .systemFont(ofSize: NSFont.systemFontSize)
        detail.textContainerInset = NSSize(width: 6, height: 6)
        detail.autoresizingMask = [.width]
        detail.isVerticallyResizable = true
        detail.textContainer?.widthTracksTextView = true
        preview.documentView = detail
        form.add(preview)
        preview.heightAnchor.constraint(equalToConstant: 108).isActive = true
        let search = form.button(Strings.text("links.search", "Search"), identifier: "links.search") { [weak self] in
            self?.search()
        }
        var order: [NSView] = [scope, search, list, detail]
        if repair != nil {
            let button = form.button(Strings.text("repair.include", "Include File"), identifier: "links.include") {
                [weak self] in
                self?.toggle()
            }
            includeButton = button
            order.append(button)
        }
        let action =
            repair == nil ? Strings.text("links.open", "Open Reference") : Strings.text("repair.apply", "Apply Edits")
        let open = form.button(action, identifier: "links.open") { [weak self] in
            guard let self else { return }
            if let repair = self.repair { self.apply(repair) } else { self.openReference() }
        }
        let cancel = form.button(Strings.text("links.cancel", "Cancel"), identifier: "links.cancel", cancel: true) {
            [weak self] in self?.cancel()
        }
        closeButton = cancel
        form.cycleTab(through: order + [open, cancel])
        form.shouldCloseWindow = { [weak self] in
            guard let self, self.applying else { return true }
            self.cancel()
            return false
        }
        form.onClose = { [weak self] in
            self?.progress?.cancel()
            self?.work?.cancel()
        }
        reset()
        form.window.initialFirstResponder = scope
        form.show(parent: parent)
    }

    @objc private func reset() {
        guard !applying, report == nil else { return }
        inspected = nil
        plans.removeAll()
        included.removeAll()
        counts = ""
        hits.removeAll()
        list.reloadData()
        showSelection()
        scope.toolTip = scope.title
        status.stringValue =
            repair != nil
            ? Strings.text("repair.ready", "Search visible Markdown files for links to the former name.")
            : Strings.text(
                "links.ready", "Search other visible Markdown files, including unsaved changes in open tabs.")
    }

    private func search() {
        guard work == nil, report == nil, folders.indices.contains(scope.indexOfSelectedItem) else { return }
        reset()
        let root = folders[scope.indexOfSelectedItem]
        guard current(root) else {
            status.stringValue = FormFailure.documentChanged.localizedDescription
            return
        }
        let progress = Progress(totalUnitCount: 1)
        self.progress = progress
        scope.isEnabled = false
        form.setActionEnabled("links.search", false)
        status.stringValue = Strings.text("links.busy", "Searching Markdown files…")
        let caret = editor.selectionCaret
        work = Task { @MainActor in
            defer {
                work = nil
                self.progress = nil
                scope.isEnabled = true
                form.setActionEnabled("links.search", true)
            }
            do {
                if let repair {
                    try await self.propose(repair, root: root, progress: progress)
                } else {
                    guard let heading, let data = editor.checkedUTF8Data else { throw FormFailure.documentChanged }
                    let indexed = await Task.detached(priority: .userInitiated) {
                        let tree = TTStructureSnapshot.parse(
                            grammar: "markdown", bytes: data, previous: nil, prefix: 0,
                            suffix: 0, progress: progress)
                        return MarkdownHeading.index(tree, bytes: data, progress: progress, requireComplete: true)?
                            .last(where: { $0.byte <= caret })
                    }.value
                    try Task.checkCancellation()
                    guard let indexed, indexed.byte == heading.byte,
                        indexed.fragment.utf8.elementsEqual(heading.fragment.utf8)
                    else {
                        throw WorkspaceError.invalid(
                            Strings.text(
                                "links.index",
                                "TextTank couldn’t verify every heading. Check the section and try again."))
                    }
                    guard current(root) else { throw FormFailure.documentChanged }
                    let target = try await MovedLinks.inspect(file)
                    try Task.checkCancellation()
                    guard try target.existing() === document else { throw FormFailure.documentChanged }
                    inspected = target
                    let results = try await ReferenceSearch.scan(
                        root: root, target: file, fragment: heading.fragment, progress: progress)
                    try Task.checkCancellation()
                    guard current(root) else { throw FormFailure.documentChanged }
                    hits = results.hits
                    list.reloadData()
                    let pattern =
                        results.limited
                        ? Strings.text(
                            "links.partial", "Partial search. References: %ld   Files checked: %ld   Items skipped: %ld"
                        )
                        : Strings.text("links.count", "References: %ld   Files checked: %ld   Items skipped: %ld")
                    let message = String(format: pattern, hits.count, results.scanned, results.skipped)
                    status.stringValue =
                        hits.isEmpty ? Strings.text("links.none", "No references found.") + "\n" + message : message
                }
                if !hits.isEmpty {
                    list.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                    form.window.makeFirstResponder(list)
                }
                showSelection()
            } catch {
                if !Task.isCancelled { status.stringValue = error.localizedDescription }
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { hits.count }

    private func label(_ row: Int) -> String {
        let hit = hits[row]
        if repair != nil {
            let name = WorkspaceReferencePresentation.singleLine(hit.relative)
            return included.contains(row)
                ? String(format: Strings.text("repair.included", "Included · %@"), name) : name
        }
        return String(
            format: Strings.text("links.row", "%@  ·  Line %ld"),
            WorkspaceReferencePresentation.singleLine(hit.relative), hit.line)
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard hits.indices.contains(row) else { return nil }
        let text = NSTextField(labelWithString: label(row))
        text.setAccessibilityLabel(text.stringValue)
        text.lineBreakMode = .byTruncatingMiddle
        text.toolTip = text.stringValue
        return text
    }
    func tableViewSelectionDidChange(_ notification: Notification) { showSelection() }
    private func showSelection() {
        if repair != nil {
            showEdits()
            return
        }
        form.setActionEnabled("links.open", selected != nil)
        detail.string = selected.map { label(list.selectedRow) + "\n\n" + $0.link.context } ?? ""
        detail.scrollToBeginningOfDocument(nil)
    }

    @objc private func activateRow() {
        if repair == nil { openReference() } else { toggle() }
    }

    private func openReference() {
        guard let hit = selected, folders.indices.contains(scope.indexOfSelectedItem) else { return }
        let root = folders[scope.indexOfSelectedItem]
        guard current(root) else {
            reset()
            status.stringValue = FormFailure.documentChanged.localizedDescription
            return
        }
        form.close()
        Task { @MainActor in
            do {
                _ = try await ReferenceSearch.open(hit, target: self.inspected) { self.current(root, probe: false) }
            } catch {
                self.pane.showTransientStatus(error.localizedDescription)
            }
        }
    }

    private func propose(_ repair: LinkRepair, root: URL, progress: Progress) async throws {
        let result = try await ReferenceSearch.scan(
            root: root, target: repair.old, fragment: nil, progress: progress, excluding: file)
        let old = repair.old, new = file
        let (eligible, rejected) = await Task.detached(priority: .userInitiated) {
            let groups = Dictionary(grouping: result.hits, by: { Data($0.file.path.utf8) })
            let eligible = groups.values.compactMap {
                progress.isCancelled ? nil : RepairPlan.make($0, from: old, to: new)
            }.sorted { $0.hit.relative.utf8.lexicographicallyPrecedes($1.hit.relative.utf8) }
            return (eligible, groups.count - eligible.count)
        }.value
        try Task.checkCancellation()
        guard current(root) else { throw FormFailure.documentChanged }
        plans = eligible
        hits = plans.map { $0.hit }
        let pattern =
            result.limited
            ? Strings.text("repair.partial", "Partial search. Files: %ld   Skipped: %ld   Included: %ld")
            : Strings.text("repair.count", "Files: %ld   Skipped: %ld   Included: %ld")
        counts = pattern
        skipped = result.skipped + rejected
        list.reloadData()
    }

    private var skipped = 0

    private func renameButton(_ button: NSButton?, _ text: String) {
        guard let button else { return }
        button.title = text
        let label = Strings.formAction(text, scope: form.window.title)
        button.setAccessibilityLabel(label)
        button.cell?.setAccessibilityLabel(label)
    }

    private func showEdits() {
        let row = list.selectedRow
        let ready = !applying && report == nil
        form.setActionEnabled("links.open", ready && !included.isEmpty)
        let added = row >= 0 && included.contains(row)
        form.setActionEnabled(
            "links.include", ready && plans.indices.contains(row) && (added || included.count < Self.fileLimit))
        renameButton(
            includeButton,
            added ? Strings.text("repair.exclude", "Exclude File") : Strings.text("repair.include", "Include File"))
        guard ready else { return }
        if !counts.isEmpty {
            let message = String(format: counts, plans.count, skipped, included.count)
            status.stringValue =
                plans.isEmpty ? Strings.text("repair.none", "No eligible edits found.") + "\n" + message : message
        }
        if plans.indices.contains(row) {
            let plan = plans[row]
            let changes = plan.edits.map { WorkspaceReferencePresentation.singleLine($0.before + " → " + $0.after) }
            let count = String(format: Strings.text("repair.paths", "Path changes: %ld"), changes.count)
            detail.string =
                count + " · " + WorkspaceReferencePresentation.singleLine(plan.hit.file.path)
                + "\n\n" + changes.joined(separator: "\n")
        } else {
            detail.string = ""
        }
        detail.scrollToBeginningOfDocument(nil)
    }

    private func toggle() {
        let row = list.selectedRow
        guard !applying, work == nil, report == nil, plans.indices.contains(row) else { return }
        if included.contains(row) {
            included.remove(row)
        } else if included.count < Self.fileLimit {
            included.insert(row)
        }
        list.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
        showEdits()
    }

    private func cancel() {
        guard applying else {
            form.close()
            return
        }
        work?.cancel()
        status.stringValue = Strings.text("repair.stopping", "Stopping. Completed edits will stay open.")
    }

    private func apply(_ repair: LinkRepair) {
        guard work == nil, !applying, report == nil, !included.isEmpty,
            folders.indices.contains(scope.indexOfSelectedItem)
        else { return }
        let root = folders[scope.indexOfSelectedItem]
        guard current(root) else {
            reset()
            status.stringValue = FormFailure.documentChanged.localizedDescription
            return
        }
        let summary = status.stringValue
        let selected = included.map { plans[$0] }
        applying = true
        scope.isEnabled = false
        list.isEnabled = false
        form.setActionEnabled("links.search", false)
        showEdits()
        renameButton(closeButton, Strings.text("repair.stop", "Stop"))
        form.window.makeFirstResponder(closeButton)
        work = Task { @MainActor in
            var results = [String]()
            var changed = 0
            for (index, plan) in selected.enumerated() {
                let name = WorkspaceReferencePresentation.singleLine(plan.hit.relative)
                let outcome: String
                if Task.isCancelled {
                    outcome = Strings.text("repair.untouched", "Stopped before editing")
                } else {
                    status.stringValue = String(
                        format: Strings.text("repair.working", "Checking file %ld of %ld…"), index + 1, selected.count)
                    do {
                        try await repair.apply(plan) { self.configured(root) && !Task.isCancelled }
                        outcome = Strings.text("repair.edited", "Edited · Unsaved")
                        changed += 1
                    } catch is CancellationError {
                        outcome = Strings.text("repair.stopped", "Stopped")
                    } catch FormFailure.documentChanged {
                        outcome = Strings.text(
                            "repair.changed",
                            "Unchanged. TextTank couldn’t verify the rename or source file. Check both before searching again."
                        )
                    } catch {
                        outcome = error.localizedDescription
                    }
                }
                results.append(name + " — " + outcome)
            }
            applying = false
            work = nil
            report = results.joined(separator: "\n\n")
            status.stringValue =
                summary + "\n"
                + String(
                    format: Strings.text("repair.done", "Edited: %ld   Unchanged: %ld"), changed,
                    selected.count - changed)
            detail.string = report ?? ""
            detail.scrollToBeginningOfDocument(nil)
            renameButton(closeButton, Strings.text("repair.close", "Done"))
            form.window.makeFirstResponder(detail)
        }
    }
}
