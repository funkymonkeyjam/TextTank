// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension AppDelegate {
    @objc func manageNamedBookmarkSets(_ sender: Any?) {
        guard canManageWorkspaces else { return }
        if let shown = FormPanel.visible.first(where: { $0.window.identifier?.rawValue == "bookmarkSets.manager" }) {
            shown.window.makeKeyAndOrderFront(nil)
            return
        }
        NamedBookmarkPanel(app: self).show()
    }
}

/// DS-41–45, 52, 67, 70–74, 90, 97, 100, 107. Only the private library changes on Apply.
@MainActor final class NamedBookmarkPanel: NSObject, NSTableViewDelegate, NSTableViewDataSource {
    private weak var app: AppDelegate?
    private let store: NamedBookmarkStore
    private let form = FormPanel(
        title: Strings.text("bookmarks.sets.title", "Named Bookmark Sets"),
        identifier: "bookmarkSets.manager", size: NSSize(width: 740, height: 430))
    private let sets = NSPopUpButton()
    private let marks = NSTableView()
    private let status = AnnouncingLabel(wrappingLabelWithString: "")
    private var library = NamedBookmarkLibrary()
    private var ready = false
    private var operation: Task<Void, Never>?
    private var writing = false
    private var setIndex: Int? {
        library.sets.indices.contains(sets.indexOfSelectedItem) ? sets.indexOfSelectedItem : nil
    }
    private var selectedSet: NamedBookmarkSet? { setIndex.map { library.sets[$0] } }
    private var markIndex: Int? {
        selectedSet?.marks.indices.contains(marks.selectedRow) == true ? marks.selectedRow : nil
    }
    private var selectedMark: NamedLineBookmark? { markIndex.flatMap { selectedSet?.marks[$0] } }

    init(app: AppDelegate, store: NamedBookmarkStore = NamedBookmarkStore()) {
        self.app = app
        self.store = store
    }

    private func button(_ title: String, _ action: Selector, _ id: String) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.identifier = .init("bookmarkSets." + id)
        return button
    }

    func show() {
        form.retainPresentationOwner(self)
        let setTitle = Strings.text("bookmarks.sets.set", "Set")
        let caption = NSTextField(labelWithString: setTitle)
        ControlPresentation.label(setTitle, control: sets, caption: caption)
        sets.target = self
        sets.action = #selector(didChooseSet)
        sets.identifier = .init("bookmarkSets.set")
        let new = button(Strings.text("bookmarks.sets.new", "New Set…"), #selector(newSet), "new")
        let rename = button(Strings.text("bookmarks.sets.rename", "Rename…"), #selector(renameSet), "rename")
        let delete = button(Strings.text("bookmarks.sets.delete", "Delete Set…"), #selector(deleteSet), "delete")
        sets.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let setRow = NSStackView(views: [caption, sets, new, rename, delete])
        form.add(setRow)
        let heading = Strings.text("bookmarks.sets.locations", "Bookmarked Locations")
        let column = NSTableColumn(identifier: .init("location"))
        column.title = heading
        marks.addTableColumn(column)
        marks.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        marks.delegate = self
        marks.dataSource = self
        marks.rowHeight = 28
        marks.identifier = .init("bookmarkSets.locations")
        marks.setAccessibilityLabel(heading)
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = marks
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
        form.add(scroll)
        let add = button(Strings.text("bookmarks.sets.add", "Add Bookmark…"), #selector(addBookmark), "add")
        let edit = button(Strings.text("bookmarks.sets.edit", "Edit…"), #selector(editBookmark), "edit")
        let locate = button(Strings.text("bookmarks.sets.locate", "Locate Here…"), #selector(locateBookmark), "locate")
        let remove = button(Strings.text("bookmarks.sets.remove", "Remove…"), #selector(removeBookmark), "remove")
        let actions = NSStackView(views: [add, edit, locate, remove, NSView()])
        form.add(actions)
        form.add(status)
        let close = form.button(
            Strings.text("bookmarks.sets.close", "Close"), identifier: "bookmarkSets.close", cancel: true
        ) { [weak self] in
            if self?.writing == false { self?.form.close() }
        }
        let open = form.button(Strings.text("bookmarks.sets.go", "Go to Bookmark"), identifier: "bookmarkSets.go") {
            [weak self] in self?.go()
        }
        form.window.initialFirstResponder = sets
        form.window.contentMinSize = NSSize(width: 530, height: 340)
        form.cycleTab(through: [sets, new, rename, delete, marks, add, edit, locate, remove, close, open])
        form.shouldCloseWindow = { [weak self] in self?.writing == false && self?.form.window.attachedSheet == nil }
        form.onClose = { [weak self] in self?.operation?.cancel() }
        form.show()
        updateButtons()
        operation = Task {
            do {
                let result = try await Task.detached { [store] in try store.read() }.value
                guard form.acceptsActions else { return }
                library = result
                ready = true
                operation = nil
                reload(set: nil, mark: nil)
                if library.sets.isEmpty { form.window.makeFirstResponder(new) }
            } catch { failure(error) }
        }
    }

    private func failure(_ error: Error) {
        operation = nil
        guard form.acceptsActions else { return }
        form.showValidation(error)
        updateButtons()
    }

    private func updateButtons() {
        let enabled = ready && operation == nil && !writing
        for view in form.body.arrangedSubviews.compactMap({ $0 as? NSStackView }).flatMap(\.arrangedSubviews) {
            guard let control = view as? NSControl, let id = control.identifier?.rawValue else { continue }
            switch id {
            case "bookmarkSets.new": control.isEnabled = enabled
            case "bookmarkSets.set", "bookmarkSets.rename", "bookmarkSets.delete", "bookmarkSets.add":
                control.isEnabled = enabled && selectedSet != nil
            default: control.isEnabled = enabled && selectedMark != nil
            }
        }
        marks.isEnabled = enabled
        form.setActionEnabled("bookmarkSets.go", enabled && selectedMark != nil)
        form.setActionEnabled("bookmarkSets.close", !writing)
    }

    private func reload(set: UUID?, mark: UUID?) {
        sets.removeAllItems()
        sets.addItems(withTitles: library.sets.map { WorkspaceReferencePresentation.singleLine($0.name) })
        if let index = library.sets.firstIndex(where: { $0.id == set }) { sets.selectItem(at: index) }
        didChooseSet()
        if let index = selectedSet?.marks.firstIndex(where: { $0.id == mark }) {
            marks.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            marks.scrollRowToVisible(index)
        }
        updateButtons()
    }

    @objc private func didChooseSet() {
        marks.deselectAll(nil)
        marks.reloadData()
        form.clearValidation()
        status.stringValue =
            selectedSet == nil
            ? Strings.text("bookmarks.sets.createHint", "Create a set to keep labeled locations across files.")
            : Strings.text(
                "bookmarks.sets.hint",
                "Add a line from the active Source view. Labels and optional notes are stored on this Mac.")
        updateButtons()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { selectedSet?.marks.count ?? 0 }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let set = selectedSet, set.marks.indices.contains(row) else { return nil }
        let mark = set.marks[row]
        let value = String(
            format: Strings.text("bookmarks.sets.row", "%1$@ — %2$@, line %3$@"),
            WorkspaceReferencePresentation.singleLine(mark.label), WorkspaceReferencePresentation.singleLine(mark.path),
            Strings.number(mark.line))
        let label = NSTextField(labelWithString: value)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = value
        label.setAccessibilityLabel(value)
        return label
    }
    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    private var canEdit: Bool {
        ready && operation == nil && !writing && form.acceptsActions && form.window.attachedSheet == nil
            && app?.canManageWorkspaces == true
    }

    private typealias Selection = (set: UUID?, mark: UUID?)

    /// Separate editable drafts from the captured, committed value. Validation leaves the draft in place.
    private func present(
        _ sheet: FormPanel, controls: [NSView], applyTitle: String = Strings.text("bookmarks.sets.apply", "Apply"),
        mutate: @escaping (inout NamedBookmarkLibrary) throws -> Selection
    ) {
        let prior = library
        let cancel = sheet.button(
            Strings.text("bookmarks.sets.cancel", "Cancel"), identifier: "bookmarkSets.draft.cancel", cancel: true
        ) { [weak sheet, weak self] in
            if self?.writing == false { sheet?.close() }
        }
        let apply = sheet.button(applyTitle, identifier: "bookmarkSets.draft.apply") { [weak self, weak sheet] in
            guard let self, let sheet, !self.writing, self.app?.canManageWorkspaces == true,
                sheet.commitEditing(), self.form.acceptsActions
            else { return }
            do {
                var draft = prior
                let selection = try mutate(&draft)
                try draft.validate()
                self.writing = true
                self.updateButtons()
                sheet.setActionEnabled("bookmarkSets.draft.apply", false)
                sheet.setActionEnabled("bookmarkSets.draft.cancel", false)
                let next = draft
                Task {
                    do {
                        try await Task.detached { [store = self.store] in try store.save(next, replacing: prior) }.value
                        self.writing = false
                        sheet.close()
                        guard self.form.acceptsActions else { return }
                        self.library = next
                        self.reload(set: selection.set, mark: selection.mark)
                    } catch {
                        self.writing = false
                        sheet.setActionEnabled("bookmarkSets.draft.apply", true)
                        sheet.setActionEnabled("bookmarkSets.draft.cancel", true)
                        sheet.showValidation(error)
                        self.updateButtons()
                    }
                }
            } catch { sheet.showValidation(error) }
        }
        sheet.window.initialFirstResponder = controls.first ?? cancel
        sheet.cycleTab(through: controls + [cancel, apply])
        sheet.shouldCloseWindow = { [weak self] in self?.writing == false }
        sheet.onClose = { [weak self] in
            guard let self, self.form.acceptsActions else { return }
            self.form.window.makeFirstResponder(self.selectedSet == nil ? self.sets : self.marks)
        }
        sheet.show(parent: form.window)
    }

    @objc private func newSet() { editSet(renaming: false) }
    @objc private func renameSet() { editSet(renaming: true) }
    private func editSet(renaming: Bool) {
        guard canEdit else { return }
        let index = renaming ? setIndex : nil
        if renaming && index == nil { return }
        let sheet = FormPanel(
            title: renaming
                ? Strings.text("bookmarks.sets.renameTitle", "Rename Bookmark Set")
                : Strings.text("bookmarks.sets.newTitle", "New Bookmark Set"),
            identifier: "bookmarkSets.name", size: NSSize(width: 480, height: 150))
        let name = sheet.field(
            Strings.text("bookmarks.sets.name", "Set name"), value: index.map { library.sets[$0].name } ?? "",
            identifier: "bookmarkSets.draft.name")
        present(sheet, controls: [name]) { draft in
            let text = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if let index {
                draft.sets[index].name = text
                return (draft.sets[index].id, nil)
            }
            let set = NamedBookmarkSet(name: text)
            draft.sets.append(set)
            return (set.id, nil)
        }
    }

    @objc private func deleteSet() { confirmRemoval(wholeSet: true) }
    @objc private func removeBookmark() { confirmRemoval(wholeSet: false) }
    private func confirmRemoval(wholeSet: Bool) {
        guard canEdit, let si = setIndex else { return }
        let mi = markIndex
        guard wholeSet || mi != nil else { return }
        let sheet = FormPanel(
            title: wholeSet
                ? Strings.text("bookmarks.sets.deleteTitle", "Delete Bookmark Set")
                : Strings.text("bookmarks.sets.removeTitle", "Remove Bookmark"),
            identifier: "bookmarkSets.removeReview", size: NSSize(width: 500, height: 180))
        let item = wholeSet ? library.sets[si].name : selectedMark?.label ?? ""
        sheet.note(
            String(
                format: Strings.text(
                    "bookmarks.sets.removeDetail",
                    "Remove “%@” and its local notes? You can’t undo this. Ordinary line bookmarks stay in the editor."),
                WorkspaceReferencePresentation.singleLine(item)))
        present(
            sheet, controls: [],
            applyTitle: wholeSet
                ? Strings.text("bookmarks.sets.confirmDelete", "Delete Set")
                : Strings.text("bookmarks.sets.confirmRemove", "Remove")
        ) { draft in
            if wholeSet {
                draft.sets.remove(at: si)
                return (nil, nil)
            }
            if let mi { draft.sets[si].marks.remove(at: mi) }
            return (draft.sets[si].id, nil)
        }
    }

    @objc private func addBookmark() { draftBookmark(adding: true, locating: false) }
    @objc private func editBookmark() { draftBookmark(adding: false, locating: false) }
    @objc private func locateBookmark() { draftBookmark(adding: false, locating: true) }

    private func draftBookmark(adding: Bool, locating: Bool) {
        guard canEdit, let si = setIndex else { return }
        let mi = adding ? nil : markIndex
        guard adding || mi != nil else { return }
        let original = mi.map { library.sets[si].marks[$0] }
        let title =
            adding
            ? Strings.text("bookmarks.sets.addTitle", "Add Bookmark")
            : locating
                ? Strings.text("bookmarks.sets.locateTitle", "Locate Bookmark Here")
                : Strings.text("bookmarks.sets.editTitle", "Edit Bookmark")
        let sheet = FormPanel(title: title, identifier: "bookmarkSets.mark", size: NSSize(width: 600, height: 310))
        do {
            var controls = [NSView]()
            var getTarget: (() throws -> NamedLineBookmark)?
            if adding || locating {
                guard let pane = app?.currentDocumentController, pane.viewMode != .preview,
                    let doc = pane.document as? TextDocument
                else { throw NamedLineBookmark.needsSource }
                let editor = pane.activeEditor
                let currentLine = editor.historyLine(at: editor.selectionCaret)
                let first = try NamedLineBookmark.capture(document: doc, editor: editor, line: currentLine)
                sheet.note(WorkspaceReferencePresentation.singleLine(first.path))
                let picker = NSPopUpButton()
                picker.identifier = .init("bookmarkSets.draft.line")
                let heading = Strings.text("bookmarks.sets.sourceLine", "Source line")
                let caption = NSTextField(labelWithString: heading)
                ControlPresentation.label(heading, control: picker, caption: caption)
                let marked = editor.firstBookmarkLines(257)
                let lines = [currentLine] + marked.prefix(256).map { $0.intValue + 1 }.filter { $0 != currentLine }
                picker.addItem(
                    withTitle: String(
                        format: Strings.text("bookmarks.sets.currentLine", "Current line %@"),
                        Strings.number(currentLine)))
                for line in lines.dropFirst() {
                    picker.addItem(
                        withTitle: String(
                            format: Strings.text("bookmarks.sets.markedLine", "Bookmarked line %@"),
                            Strings.number(line)))
                }
                sheet.add(NSStackView(views: [caption, picker]))
                if marked.count > 256 {
                    sheet.note(
                        Strings.text(
                            "bookmarks.sets.markerLimit",
                            "Showing the first 256 line bookmarks. For another line, select it in Source first."))
                }
                controls.append(picker)
                getTarget = { [weak app, weak pane, weak doc, weak editor] in
                    guard let pane, let doc, let editor, app?.currentDocumentController === pane,
                        pane.activeEditor === editor,
                        pane.viewMode != .preview, lines.indices.contains(picker.indexOfSelectedItem)
                    else { throw NamedLineBookmark.stale }
                    let target = try NamedLineBookmark.capture(
                        document: doc, editor: editor, line: lines[picker.indexOfSelectedItem])
                    guard target.path.utf8.elementsEqual(first.path.utf8), target.version == first.version else {
                        throw NamedLineBookmark.stale
                    }
                    return target
                }
            }
            if locating, let original {
                sheet.note(
                    String(
                        format: Strings.text(
                            "bookmarks.sets.locateFrom", "Replace the location of “%1$@” at %2$@, line %3$@?"),
                        WorkspaceReferencePresentation.singleLine(original.label),
                        WorkspaceReferencePresentation.singleLine(original.path),
                        Strings.number(original.line)))
            }
            let label =
                locating
                ? nil
                : sheet.field(
                    Strings.text("bookmarks.sets.label", "Label"), value: original?.label ?? "",
                    identifier: "bookmarkSets.draft.label")
            let note =
                locating
                ? nil
                : sheet.field(
                    Strings.text("bookmarks.sets.note", "Local note"), value: original?.note ?? "",
                    identifier: "bookmarkSets.draft.note")
            if let label, let note {
                label.placeholderString = Strings.text("bookmarks.sets.labelHint", "Defaults to the chosen line number")
                note.placeholderString = Strings.text("bookmarks.sets.noteHint", "Optional")
                controls += [label, note]
            }
            present(sheet, controls: controls) { draft in
                let target = try getTarget?()
                guard var mark = original ?? target else { throw NamedLineBookmark.needsSource }
                if locating, let target { mark = mark.located(at: target) }
                if let label, let note {
                    let text = label.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    mark.label = adding && text.isEmpty ? mark.label : text
                    mark.note = note.stringValue.isEmpty ? nil : note.stringValue
                }
                if let mi { draft.sets[si].marks[mi] = mark } else { draft.sets[si].marks.append(mark) }
                return (draft.sets[si].id, mark.id)
            }
        } catch { form.showValidation(error) }
    }

    private func go() {
        guard canEdit, let mark = selectedMark else { return }
        form.clearValidation()
        let before = library
        let stillCurrent = ExactLocation.navigationStillCurrent()
        operation = Task {
            do {
                let current = try await Task.detached { [store] in try store.read().encoded() }.value
                guard try current == before.encoded(), form.acceptsActions, selectedMark?.id == mark.id, stillCurrent()
                else {
                    throw FormFailure.changed
                }
                try Task.checkCancellation()
                _ = try await ExactLocation.open(bookmark: mark)
                form.close()
            } catch {
                failure(error)
                if form.acceptsActions {
                    status.stringValue = Strings.text(
                        "bookmarks.sets.locateHint",
                        "To relocate this bookmark, open the intended file, select its line in Source and choose Locate Here."
                    )
                }
            }
        }
        updateButtons()
    }
}
