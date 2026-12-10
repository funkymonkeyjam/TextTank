// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// The list reflects committed definitions only. Locate changes references and
/// never moves a file. DS-15, DS-41–45, DS-52, DS-67, DS-70–74, DS-97, DS-100, DS-107.
@MainActor final class NamedWorkspacePanel: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private let form = FormPanel(
        title: "Named Workspaces", identifier: "namedWorkspaces.manager", size: NSSize(width: 800, height: 540))
    private let list = NSTableView()
    private let references = NSTableView()
    private let status = AnnouncingLabel(labelWithString: "")
    private lazy var name = form.field("Name", value: "", identifier: "namedWorkspaces.name")
    private let store: NamedWorkspaceStore
    private let capture: @MainActor (String) async throws -> NamedWorkspace
    private let open: (NamedWorkspace) -> Void
    private var entries: [NamedWorkspace] = []
    private var details: [(label: String, url: URL?, folder: Bool)] = []
    private var loaded = false
    private var busy = false
    private var saving = false

    init(
        store: NamedWorkspaceStore = NamedWorkspaceStore(),
        capture: @escaping @MainActor (String) async throws -> NamedWorkspace, open: @escaping (NamedWorkspace) -> Void
    ) {
        self.store = store
        self.capture = capture
        self.open = open
        super.init()
    }

    func show() {
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 700, height: 480)
        form.note(
            "Save Current keeps folder and saved document paths, layout and all global saved searches, including search terms, privately on this Mac. It excludes document contents and untitled tabs."
        )
        let workspaces = scroll(list, title: "Saved workspaces", id: "namedWorkspaces.list")
        let items = scroll(references, title: "Folders, documents and searches", id: "namedWorkspaces.references")
        let row = NSStackView(views: [workspaces, items])
        row.spacing = 12
        form.add(row)
        NSLayoutConstraint.activate([
            workspaces.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.32),
            workspaces.heightAnchor.constraint(equalTo: row.heightAnchor),
            items.heightAnchor.constraint(equalTo: row.heightAnchor),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 116)
        ])
        name.placeholderString = "Enter a new name to save or rename"
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        form.note(
            "Open adds folders and documents without closing tabs. Layout is restored only when no tabs are open. Searches don’t run. Git marks pause for this session until you enable them."
        )
        status.identifier = .init("namedWorkspaces.status")
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        form.add(status)
        let save = form.button("Save Current", identifier: "namedWorkspaces.save") { [weak self] in
            self?.saveCurrent()
        }
        let rename = form.button("Rename", identifier: "namedWorkspaces.rename") { [weak self] in self?.rename() }
        let locate = form.button("Locate…", identifier: "namedWorkspaces.locate") { [weak self] in self?.locate() }
        let delete = form.button("Delete…", identifier: "namedWorkspaces.delete") { [weak self] in
            self?.confirmDelete()
        }
        let cancel = form.button("Cancel", identifier: "namedWorkspaces.cancel", cancel: true) { [weak self] in
            guard let self, !self.saving else { return }
            self.form.close()
        }
        let open = form.button("Open", identifier: "namedWorkspaces.open") { [weak self] in self?.openSelection() }
        form.cycleTab(through: [list, references, name, save, rename, locate, delete, cancel, open])
        form.shouldCloseWindow = { [weak self] in self?.saving != true && self?.form.window.attachedSheet == nil }
        form.show()
        run("Loading workspaces…") { [store] in
            let values = try await Task.detached { try store.read() }.value
            guard self.form.acceptsActions else { return }
            self.loaded = true
            self.reload(values, selecting: nil)
            self.status.stringValue =
                values.isEmpty
                ? "Enter a name to save your current workspace."
                : "Choose a workspace to open, or select a path to locate it."
        }
    }

    private func scroll(_ table: NSTableView, title: String, id: String) -> NSScrollView {
        let column = NSTableColumn(identifier: .init(id))
        column.title = title
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.identifier = .init(id)
        table.setAccessibilityLabel(title)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.rowHeight = 28
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table
        return scroll
    }

    func numberOfRows(in tableView: NSTableView) -> Int { tableView === list ? entries.count : details.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard (0..<numberOfRows(in: tableView)).contains(row) else { return nil }
        let label = NSTextField(labelWithString: tableView === list ? entries[row].name : details[row].label)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = label.stringValue
        return label
    }

    private var selected: NamedWorkspace? {
        entries.indices.contains(list.selectedRow) ? entries[list.selectedRow] : nil
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if notification.object as? NSTableView === list { showDetails() }
        refresh()
    }

    private func reload(_ values: [NamedWorkspace], selecting id: UUID?) {
        entries = values
        list.reloadData()
        if !values.isEmpty {
            let index = values.firstIndex { $0.id == id } ?? 0
            list.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            list.scrollRowToVisible(index)
        }
        showDetails()
    }

    private func showDetails() {
        name.stringValue = selected?.name ?? ""
        details.removeAll()
        if let entry = selected {
            for folder in entry.folders { details.append(("Folder — \(folder.path)", folder, true)) }
            for file in entry.session.files {
                details.append(("Document — \(file.path)", URL(fileURLWithPath: file.path, isDirectory: false), false))
            }
            for search in entry.searches {
                if let folder = search.settings.folder {
                    details.append(("Search — \(search.name) — \(folder.path)", folder, true))
                } else {
                    details.append(("Search — \(search.name) — Workspace folders", nil, false))
                }
            }
        }
        references.deselectAll(nil)
        references.reloadData()
        form.clearValidation()
    }

    private func refresh() {
        let enabled = loaded && !busy
        list.isEnabled = enabled
        references.isEnabled = enabled
        name.isEnabled = enabled
        form.setActionEnabled("namedWorkspaces.cancel", !saving)
        form.setActionEnabled("namedWorkspaces.save", enabled)
        for id in ["rename", "delete", "open"] {
            form.setActionEnabled("namedWorkspaces." + id, enabled && selected != nil)
        }
        let index = references.selectedRow
        form.setActionEnabled(
            "namedWorkspaces.locate",
            enabled && selected != nil && details.indices.contains(index)
                && details[index].url != nil)
    }

    private func run(
        _ message: String, writing: Bool = false, editingReference: Bool = false,
        operation: @escaping @MainActor () async throws -> Void
    ) {
        guard form.acceptsActions, !busy else { return }
        busy = true
        saving = writing
        form.clearValidation()
        status.stringValue = message
        refresh()
        Task {
            do {
                try await operation()
                busy = false
                saving = false
                if form.acceptsActions {
                    refresh()
                    let target: NSView = entries.isEmpty ? name : references.selectedRow >= 0 ? references : list
                    if form.window.attachedSheet == nil { form.window.makeFirstResponder(target) }
                }
            } catch {
                busy = false
                saving = false
                guard form.acceptsActions else { return }
                refresh()
                status.stringValue =
                    loaded
                    ? "Review the message below and try again."
                    : "Couldn’t load workspaces. Close this window and try again."
                form.showValidation(error, field: editingReference ? references : writing ? name : nil)
            }
        }
    }

    private func persist(_ values: [NamedWorkspace], selecting id: UUID?, message: String) async throws {
        let previous = entries
        try await Task.detached { [store] in try store.save(values, replacing: previous) }.value
        guard form.acceptsActions else { return }
        reload(values, selecting: id)
        status.stringValue = message
    }

    private var ready: Bool {
        loaded && !busy && form.acceptsActions && form.window.attachedSheet == nil && form.commitEditing()
    }

    private func saveCurrent() {
        guard ready else { return }
        let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        run("Saving workspace…", writing: true) {
            let new = try await self.capture(title)
            try await self.persist(self.entries + [new], selecting: new.id, message: "Saved the current workspace.")
        }
    }

    private func rename() {
        guard ready, let entry = selected else { return }
        var updated = entries
        updated[list.selectedRow].name = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        run("Renaming workspace…", writing: true) {
            try await self.persist(updated, selecting: entry.id, message: "Renamed the workspace.")
        }
    }

    private func confirmDelete() {
        guard ready, let entry = selected else { return }
        let alert = TTAlert()
        alert.messageText = "Delete “\(entry.name)”?"
        alert.informativeText =
            "Only this workspace definition will be deleted. Files and open tabs stay unchanged. You can’t undo this."
        alert.addButton(withTitle: "Cancel", role: .cancel)
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.beginSheetModal(for: form.window) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn, self.selected?.id == entry.id else { return }
            self.run("Deleting workspace…", writing: true) {
                try await self.persist(
                    self.entries.filter { $0.id != entry.id }, selecting: nil, message: "Deleted the workspace.")
            }
        }
    }

    private func locate() {
        guard ready, let entry = selected, details.indices.contains(references.selectedRow) else { return }
        let item = details[references.selectedRow]
        guard let old = item.url else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = item.folder
        picker.canChooseFiles = !item.folder
        picker.allowsMultipleSelection = false
        picker.resolvesAliases = false
        picker.canDownloadUbiquitousContents = false
        picker.prompt = "Locate"
        picker.message =
            item.folder
            ? Strings.text(
                "workspace.relink.reviewHint",
                "Choose the new folder, then review the saved paths before applying changes.")
            : "Choose the new location of “\(old.lastPathComponent)”. This updates the saved workspace only."
        let referenceIndex = references.selectedRow
        picker.beginSheetModal(for: form.window) { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = picker.url, self.selected?.id == entry.id else {
                self.form.window.makeFirstResponder(self.references)
                return
            }
            self.run(
                item.folder
                    ? Strings.text("workspace.relink.checking", "Checking saved paths…") : "Updating the saved path…",
                writing: !item.folder, editingReference: true
            ) {
                let review = try await Task.detached { try WorkspaceRelinkReview(entry, from: old, to: url) }.value
                guard self.form.acceptsActions else { return }
                if item.folder {
                    self.reviewRelink(review, referenceIndex: referenceIndex)
                } else {
                    try await self.applyRelink(review, includePathMatches: false, referenceIndex: referenceIndex)
                }
            }
        }
    }

    private func reviewRelink(_ review: WorkspaceRelinkReview, referenceIndex: Int) {
        let sheet = FormPanel(
            title: Strings.text("workspace.relink.title", "Review Folder Relink"), identifier: "namedWorkspaces.relink",
            size: NSSize(width: 700, height: 460))
        sheet.note(
            String(
                format: Strings.text(
                    "workspace.relink.summary", "Review the references in “%@”. Apply updates its saved paths."),
                review.original.name))
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        guard let text = scroll.documentView as? NSTextView else { return }
        text.isEditable = false
        text.isSelectable = true
        text.font = .preferredFont(forTextStyle: .body)
        text.setAccessibilityLabel(
            Strings.text("workspace.relink.axPaths", "Reviewed folder, document and search paths"))
        text.identifier = .init("namedWorkspaces.relink.paths")
        text.string = review.rows.map {
            String(
                format: Strings.text("workspace.relink.row", "%1$@ · %2$@\nFrom: %3$@\nTo: %4$@"),
                WorkspaceReferencePresentation.singleLine($0.label),
                $0.match.title, WorkspaceReferencePresentation.singleLine($0.old.path),
                WorkspaceReferencePresentation.singleLine($0.destination.path))
        }.joined(separator: "\n\n")
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        sheet.add(scroll)
        let legacy = NSButton(
            checkboxWithTitle: Strings.text(
                "workspace.relink.includeLegacy", "Include path matches with no saved identity"), target: nil,
            action: nil)
        legacy.identifier = .init("namedWorkspaces.relink.includePathMatches")
        let hasPathMatches = review.rows.contains { $0.match == .pathOnly }
        if hasPathMatches { sheet.add(legacy) }
        sheet.note(
            Strings.text(
                "workspace.relink.locateOthers",
                "Missing, different and unavailable items keep their saved paths. Use Locate for those items separately."
            ))
        let cancel = sheet.button(
            Strings.text("workspace.relink.cancel", "Cancel"), identifier: "namedWorkspaces.relink.cancel", cancel: true
        ) { [weak sheet] in
            sheet?.close()
        }
        let apply = sheet.button(
            Strings.text("workspace.relink.apply", "Apply"), identifier: "namedWorkspaces.relink.apply"
        ) { [weak self, weak sheet] in
            guard let self, let sheet, self.selected?.id == review.original.id else { return }
            let include = legacy.state == .on
            sheet.close()
            self.run(
                Strings.text("workspace.relink.writing", "Updating the saved paths…"), writing: true,
                editingReference: true
            ) {
                try await self.applyRelink(review, includePathMatches: include, referenceIndex: referenceIndex)
            }
        }
        sheet.onClose = { [weak self] in
            guard let self, self.form.acceptsActions else { return }
            self.status.stringValue = Strings.text("workspace.relink.select", "Choose a reference to locate it.")
            self.form.window.makeFirstResponder(self.references)
        }
        sheet.window.initialFirstResponder = text
        sheet.cycleTab(through: hasPathMatches ? [text, legacy, cancel, apply] : [text, cancel, apply])
        sheet.show(parent: form.window)
    }

    private func applyRelink(_ review: WorkspaceRelinkReview, includePathMatches: Bool, referenceIndex: Int)
        async throws
    {
        let previous = entries
        guard let index = previous.firstIndex(where: { $0.id == review.original.id }) else { throw FormFailure.changed }
        let values = try await Task.detached { [store] in
            var next = previous
            let updated = try review.applied(includePathMatches: includePathMatches)
            next[index] = updated
            try store.save(next, replacing: previous) {
                try review.requireCurrent(includePathMatches: includePathMatches)
            }
            return next
        }.value
        guard form.acceptsActions else { return }
        reload(values, selecting: review.original.id)
        if details.indices.contains(referenceIndex) {
            references.selectRowIndexes(IndexSet(integer: referenceIndex), byExtendingSelection: false)
            references.scrollRowToVisible(referenceIndex)
        }
        status.stringValue = Strings.text("workspace.relink.applied", "Updated the reviewed workspace references.")
    }

    private func openSelection() {
        guard ready, let entry = selected else { return }
        run("Checking the saved workspace…") { [store] in
            try await Task.detached {
                guard let latest = try store.read().first(where: { $0.id == entry.id }) else {
                    throw FormFailure.changed
                }
                try SavedConfiguration.requireUnchanged(latest, since: SavedConfiguration.bytes(entry))
            }.value
            guard self.form.acceptsActions else { return }
            self.form.close()
            self.open(entry)
        }
    }
}
